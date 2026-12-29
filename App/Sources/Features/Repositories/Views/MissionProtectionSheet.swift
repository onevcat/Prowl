import ComposableArchitecture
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
            Text("Worktrees in use by Missions").font(.headline)
            Text(
              "Closing these Missions stops their panes, including those of child Missions. You may lose unsaved work.")
            ScrollView {
              VStack(alignment: .leading, spacing: 10) {
                ForEach(protection.missions, id: \.id) { mission in
                  VStack(alignment: .leading) {
                    Text(verbatim: mission.name).bold()
                    Text("Panes: \(protection.panes[mission.id, default: []].count)")
                    Text(verbatim: "\(mission.id) · \(mission.worktree.path)").foregroundStyle(.secondary)
                  }
                }
              }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 138).textSelection(.enabled)
            Text("The worktrees will stay. To archive or delete them, make a new request.")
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
}
