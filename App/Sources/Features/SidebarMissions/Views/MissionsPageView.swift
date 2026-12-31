import ComposableArchitecture
import SwiftUI

/// One list of all open Missions (docs-ai 103.045). It reads the Missions, the names of the worktrees and the pane
/// with the focus itself, so their changes do not draw the list of repositories again.
struct MissionsPageView: View {
  let store: StoreOf<RepositoriesFeature>
  let terminalManager: WorktreeTerminalManager
  /// The place of Active Agents, which is above the end of the list.
  let bottomPadding: Double
  @State private var pointer = PointerRest()
  // Optional: the tests of the page have none.
  @Environment(StoreOf<NeedsYouFeature>.self) private var needsYou: StoreOf<NeedsYouFeature>?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    VStack(spacing: 0) {
      if let command = store.activeAgents.missionPauseCommands.first(where: { $0.missionID == nil && !$0.paused }) {
        AllMissionsPausedView(help: command.detail) { store.send(.activeAgents(.missionPauseTapped(command))) }
      }
      list
    }
  }

  private var list: some View {
    let page = store.missions.page
    let names = SidebarListView.activeAgentWorktreeMetadata(
      repositories: store.repositories, customTitles: store.repositoryCustomTitles)
    let focusedPane = Self.focusedPane(state: store.state, terminalManager: terminalManager)
    return ScrollViewReader { scrollProxy in
      ScrollView {
        // Not lazy, as the list of repositories: a jump needs the place of each row.
        VStack(spacing: 1) {
          if page.groups.isEmpty { MissionsEmptyView { store.send(.missions(.newMissionTapped)) } }
          ForEach(page.groups) { group in
            rootView(group, names: names, focusedPane: focusedPane)
            if !store.missions.closedCoordinatorIDs.contains(group.id), !group.children.isEmpty {
              VStack(spacing: 1) {
                ForEach(group.children) { child in
                  missionView(child.row, parentName: child.parentName, names: names, focusedPane: focusedPane)
                }
              }
              .padding(.leading, 12)
              .overlay(alignment: .leading) {
                Rectangle()
                  .fill(.separator)
                  .frame(width: 1)
                  .padding(.leading, 17)
                  .accessibilityHidden(true)
              }
            }
          }
          ClosedMissionsView(store: store, names: names)
        }
        // A scroll view is only as wide as its content, and an empty list has no width for its text.
        .frame(maxWidth: .infinity)
        .padding(.vertical, 2)
        .padding(.bottom, bottomPadding)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: page.rowIDs)
      }
      .scrollIndicators(.never)
      .safeAreaInset(edge: .top, spacing: 0) {
        if !page.groups.isEmpty { newMissionButton }
      }
      .contentShape(.rect)
      .onContinuousHover { phase in
        switch phase {
        case .active: pointer.moved()
        case .ended: pointer.left()
        }
      }
      .onAppear { pointer.onChange = { store.send(.missions(.orderHeld($0))) } }
      .onDisappear { pointer.left() }
      .task(id: store.missions.reveal) {
        guard let id = store.missions.reveal?.missionID else { return }
        // A group that opens for this row must have its rows first.
        await Task.yield()
        await Task.yield()
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { scrollProxy.scrollTo(id, anchor: .center) }
      }
    }
  }

  private var newMissionButton: some View {
    Button {
      store.send(.missions(.newMissionTapped))
    } label: {
      Label("New Mission…", systemImage: "plus")
        .frame(maxWidth: .infinity)
    }
    .help("Describe work, and a coordinator splits it into Missions")
    .accessibilityIdentifier("new-mission")
    .padding(.horizontal, 10)
    .padding(.vertical, 6)
    .background(.bar)
  }

  static func focusedPane(state: RepositoriesFeature.State, terminalManager: WorktreeTerminalManager) -> UUID? {
    // No worktree is selected on the canvas: its card with the focus counts.
    let worktreeID =
      state.isShowingCanvas ? terminalManager.canvasFocusedWorktreeID : state.selectedTerminalWorktree?.id
    return worktreeID.flatMap { terminalManager.stateIfExists(for: $0)?.activeSurfaceID }
  }

  // The rows read the store, not a copy of its state: SwiftUI can draw one row again without this body, and a copy
  // from the last run of the body is old then.
  @ViewBuilder
  private func rootView(
    _ group: MissionPage.Group, names: ActiveAgentWorktreeMetadata, focusedPane: UUID?
  ) -> some View {
    switch group.root {
    case .mission(let row):
      missionView(row, names: names, focusedPane: focusedPane)
    case .coordinator(let row):
      MissionCoordinatorRowView(
        row: row, missionCount: group.children.count, isOpen: !store.missions.closedCoordinatorIDs.contains(row.id),
        isSelected: focusedPane != nil && row.pane?.surfaceID == focusedPane,
        isActing: store.missions.recovering.contains(row.id), failure: store.missions.failures[row.id],
        needsYou: needsYou,
        onTap: { send(.rowTapped(row.id)) }, onToggle: { send(.chevronTapped(row.id)) },
        onAct: { store.send(.missions(.coordinatorActTapped(row.id, $0))) }
      )
      .id(row.id)
    }
  }

  private func missionView(
    _ row: MissionRow, parentName: String? = nil, names: ActiveAgentWorktreeMetadata, focusedPane: UUID?
  ) -> some View {
    MissionPageRowView(
      row: row,
      place: MissionRowPlace(parentName: parentName, worktreeID: row.worktreeID, names: names),
      isExpanded: store.missions.expandedIDs.contains(row.id),
      isSelected: focusedPane != nil && row.agents.contains { $0.pane?.surfaceID == focusedPane },
      isHighlighted: store.missions.highlightedID == row.id,
      isRecovering: store.missions.recovering.contains(row.id),
      failure: store.missions.failure(of: row),
      needsYou: needsYou,
      pause: store.activeAgents.missionPauseCommands.first { $0.missionID == row.id },
      onClose: store.missionProtection == nil
        ? { store.send(.worktreeLifecycle(.requestCloseWorktreeMissions([row.worktreeID]))) } : nil,
      onTap: { send(.rowTapped(row.id)) },
      onToggle: { send(.chevronTapped(row.id)) },
      onOpenPane: { store.send(.missions(.agentTapped($0))) },
      onRecover: { store.send(.missions(.recoveryTapped(row.id, $0))) },
      onChooseParent: { store.send(.missions(.newParentTapped(row.id))) },
      onPause: { store.send(.activeAgents(.missionPauseTapped($0))) },
      onKeepOpen: { store.send(.missions(.keepOpenTapped(row.id, $0))) },
      onWriting: { store.send(.missions(.writingChanged(row.id, $0))) }
    )
    .id(row.id)
  }

  private func send(_ action: SidebarMissionsFeature.Action) {
    store.send(.missions(action), animation: reduceMotion ? nil : .easeOut(duration: 0.2))
  }
}

/// Each other pause stays, so the rows keep their own button.
private struct AllMissionsPausedView: View {
  let help: String
  let onResume: () -> Void

  var body: some View {
    HStack(spacing: 8) {
      Label("All Missions are paused.", systemImage: "pause.circle.fill")
        .font(.caption)
        .foregroundStyle(.secondary)
      Spacer(minLength: 0)
      Button("Resume All", action: onResume)
        .controlSize(.small)
        .fixedSize()
        .help(Text(verbatim: help))
        .accessibilityIdentifier("missions-resume-all")
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 6)
  }
}

private struct MissionsEmptyView: View {
  let onNewMission: () -> Void

  var body: some View {
    VStack(spacing: 6) {
      Text("No Missions")
        .font(.callout.weight(.semibold))
      Text("A Mission is a team of agents that works on one goal.")
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .multilineTextAlignment(.center)
    .accessibilityElement(children: .combine)
    .safeAreaInset(edge: .bottom, spacing: 12) {
      Button("New Mission…", action: onNewMission)
        .help("Describe work, and a coordinator splits it into Missions")
        .accessibilityIdentifier("new-mission-empty")
    }
    .padding(.horizontal, 24)
    .padding(.vertical, 48)
  }
}

/// The third line of a Mission.
nonisolated struct MissionRowPlace: Equatable {
  var parentName: String?
  var repository: String?
  var worktree: String?

  init(parentName: String? = nil, worktreeID: Worktree.ID, names: ActiveAgentWorktreeMetadata) {
    self.parentName = parentName
    // The ID in a Mission has no slash at its end, and the one of a folder can have it.
    for id in [worktreeID, worktreeID + "/"] where repository == nil {
      (repository, worktree) = (names.repositoryNamesByWorktreeID[id], names.branchNamesByWorktreeID[id])
    }
  }

  var text: String {
    // A folder has one name for both.
    let worktree = worktree == repository ? nil : worktree
    return [parentName.map { String(localized: "for \($0)") }, repository, worktree]
      .compactMap(\.self).joined(separator: " · ")
  }
}

/// Knows if the pointer moves. The store gets only the two changes, not each move.
@MainActor
final class PointerRest {
  var onChange: (Bool) -> Void = { _ in }
  private let clock: any Clock<Duration>
  private var isMoving = false
  private var wait: Task<Void, Never>?

  init(clock: any Clock<Duration> = ContinuousClock()) { self.clock = clock }

  func moved() {
    if !isMoving {
      isMoving = true
      onChange(true)
    }
    wait?.cancel()
    wait = Task { [weak self, clock] in
      guard (try? await clock.sleep(for: .seconds(2))) != nil else { return }
      self?.left()
    }
  }

  func left() {
    wait?.cancel()
    wait = nil
    guard isMoving else { return }
    isMoving = false
    onChange(false)
  }
}
