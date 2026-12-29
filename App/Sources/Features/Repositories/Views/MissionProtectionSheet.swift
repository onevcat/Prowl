import ComposableArchitecture
import ProwlCLIShared
import SwiftUI

/// Present from the active sheet when cleanup runs in a sheet of its own.
struct MissionProtectionSheet: ViewModifier {
  let store: StoreOf<RepositoriesFeature>
  let inCleanup: Bool

  func body(content: Content) -> some View {
    content.sheet(
      isPresented: Binding(
        get: { (store.mergedWorktreeCleanup != nil) == inCleanup && store.missionProtection != nil },
        set: { if !$0 { store.send(.worktreeLifecycle(.dismissMissionProtection)) } }
      )
    ) {
      if let protection = store.missionProtection {
        VStack(alignment: .leading, spacing: 16) {
          if let error = protection.error {
            Text(error)
          } else {
            details(of: protection)
          }
          HStack {
            Spacer()
            Button("Cancel") { store.send(.worktreeLifecycle(.dismissMissionProtection)) }
              .keyboardShortcut(.cancelAction)
            if protection.error == nil {
              Button("Close Missions", role: .destructive) {
                store.send(.worktreeLifecycle(.closeWorktreeMissions(protection)))
              }
            }
          }
        }
        .padding(24)
        // The list gives its space to the text above it. A sheet that grows can push its buttons off the screen.
        .frame(width: 460, height: protection.error == nil ? 400 : nil)
      }
    }
  }

  @ViewBuilder
  private func details(of protection: MissionProtection) -> some View {
    Text(protection.isRequested ? "Close these Missions?" : "Worktrees in use by Missions").font(.headline)
    if protection.isUpdated {
      Label(
        "New work started while this window was open. Nothing was closed. Check the list again.",
        systemImage: "exclamationmark.triangle"
      )
      .foregroundStyle(.orange)
      .fixedSize(horizontal: false, vertical: true)
    }
    Text(
      "Closing these Missions stops their panes, including those of child Missions. You may lose unsaved work."
    )
    .fixedSize(horizontal: false, vertical: true)
    ScrollView {
      VStack(alignment: .leading, spacing: 10) {
        ForEach(protection.missions, id: \.id) { mission in
          MissionProtectionRow(
            mission: mission, panes: protection.panes[mission.id, default: []],
            openWork: protection.openWork[mission.id, default: []])
        }
      }.frame(maxWidth: .infinity, alignment: .leading)
    }.textSelection(.enabled)
    Text(
      protection.isRequested
        ? "The worktrees will stay." : "The worktrees will stay. To archive or delete them, make a new request."
    )
    .fixedSize(horizontal: false, vertical: true)
  }
}

private struct MissionProtectionRow: View {
  let mission: MissionRecord
  let panes: [MissionProtection.Pane]
  let openWork: [MissionOpenWorkItem]

  var body: some View {
    VStack(alignment: .leading) {
      Text(verbatim: mission.name).bold()
      if panes.isEmpty {
        Text("No open panes. Other terminals in the worktree stay open.")
      } else {
        Text("Panes: \(panes.count)")
      }
      ForEach(panes, id: \.id) { pane in
        let reasons = reasons(for: pane)
        Label {
          Text(name(of: pane)).lineLimit(1).truncationMode(.middle)
          if !reasons.isEmpty { Text(reasons).foregroundStyle(.secondary) }
        } icon: {
          Image(systemName: reasons.isEmpty ? "terminal" : "exclamationmark.triangle").accessibilityHidden(true)
        }
      }
      if let cancelled { Text(cancelled) }
      Group {
        Text("Mission ID: \(mission.id)")
        Text("Worktree: \(mission.worktree.path)")
      }.foregroundStyle(.secondary)
    }
  }

  private func name(of pane: MissionProtection.Pane) -> String {
    let member = pane.member ?? String(localized: "a member")
    return switch pane.kind {
    case .member: pane.member ?? String(localized: "Another pane")
    case .workflowRole(let role): String(localized: "Workflow role \(role)")
    case .shell where pane.title.isEmpty: String(localized: "Terminal of \(member)")
    case .shell: String(localized: "Terminal of \(member): \(pane.title)")
    }
  }

  /// Why the pane is protected. Empty for a pane with no known work.
  private func reasons(for pane: MissionProtection.Pane) -> String {
    let item = openWork.first { $0.kind == .pane && $0.id == pane.id.uuidString }
    return (item?.reasons ?? []).map { reason in
      switch reason {
      case .recentInput: String(localized: "recent input")
      case .agentActive: String(localized: "an agent is working or waiting")
      case .longRunningCommand: String(localized: "a command is running")
      }
    }.joined(separator: ", ")
  }

  /// The work that ends without a result.
  private var cancelled: String? {
    func count(_ kind: MissionOpenWorkItem.Kind) -> Int { openWork.filter { $0.kind == kind }.count }
    let parts = [
      (count(.task), String(localized: "tasks")), (count(.question), String(localized: "questions")),
      (count(.workflow), String(localized: "workflow runs")),
    ].filter { $0.0 > 0 }.map { "\($0.1): \($0.0)" }
    guard !parts.isEmpty else { return nil }
    return String(localized: "Will be cancelled — \(parts.joined(separator: ", "))")
  }
}
