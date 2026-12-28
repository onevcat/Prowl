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
        }.padding(24).frame(width: 460)
      }
    }
  }

  @ViewBuilder
  private func details(of protection: MissionProtection) -> some View {
    Text("Worktrees in use by Missions").font(.headline)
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
            mission: mission, paneCount: protection.panes[mission.id, default: []].count,
            shells: protection.shells[mission.id, default: []],
            openWork: protection.openWork[mission.id, default: []])
        }
      }.frame(maxWidth: .infinity, alignment: .leading)
    }.frame(height: 180).textSelection(.enabled)
    Text("The worktrees will stay. To archive or delete them, make a new request.")
      .fixedSize(horizontal: false, vertical: true)
  }
}

private struct MissionProtectionRow: View {
  let mission: MissionRecord
  let paneCount: Int
  let shells: [MissionProtection.Shell]
  let openWork: [MissionOpenWorkItem]

  var body: some View {
    VStack(alignment: .leading) {
      Text(verbatim: mission.name).bold()
      if paneCount == 0 {
        Text("No open panes. Other terminals in the worktree stay open.")
      } else {
        Text("Panes: \(paneCount)")
      }
      ForEach(shells, id: \.id) { shell in
        let reasons = protectedPanes.first { $0.id == shell.id.uuidString }.map(reasonText)
        Label {
          Text(shellText(shell)).lineLimit(1).truncationMode(.middle)
          if let reasons { Text(reasons).foregroundStyle(.secondary) }
        } icon: {
          Image(systemName: reasons == nil ? "terminal" : "exclamationmark.triangle").accessibilityHidden(true)
        }
      }
      ForEach(protectedPanes.filter { pane in !shells.contains { $0.id.uuidString == pane.id } }, id: \.id) { pane in
        Label(paneText(pane), systemImage: "exclamationmark.triangle")
      }
      if let cancelled { Text(cancelled) }
      Text(verbatim: "\(mission.id) · \(mission.worktree.path)").foregroundStyle(.secondary)
    }
  }

  private func shellText(_ shell: MissionProtection.Shell) -> String {
    let member = shell.member ?? String(localized: "a member")
    guard !shell.title.isEmpty else { return String(localized: "Terminal of \(member)") }
    return String(localized: "Terminal of \(member): \(shell.title)")
  }

  private var protectedPanes: [MissionOpenWorkItem] { openWork.filter { $0.kind == .pane } }

  private func reasonText(_ pane: MissionOpenWorkItem) -> String {
    (pane.reasons ?? []).map { reason in
      switch reason {
      case .recentInput: String(localized: "recent input")
      case .agentActive: String(localized: "an agent is working or waiting")
      case .longRunningCommand: String(localized: "a command is running")
      }
    }.joined(separator: ", ")
  }

  private func paneText(_ pane: MissionOpenWorkItem) -> String {
    let reasons = reasonText(pane)
    guard let member = pane.member else { return String(localized: "A pane has unfinished work: \(reasons)") }
    return String(localized: "\(member): \(reasons)")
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
