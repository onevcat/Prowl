import ComposableArchitecture
import Foundation
import SwiftUI

struct SettingsView: View {
  @Dependency(FeatureFlags.self) private var featureFlags
  @Bindable var store: StoreOf<AppFeature>
  @Bindable var settingsStore: StoreOf<SettingsFeature>
  @Environment(\.dismiss) private var dismiss
  @State private var columnVisibility: NavigationSplitViewVisibility = .all

  init(store: StoreOf<AppFeature>) {
    self.store = store
    settingsStore = store.scope(state: \.settings, action: \.settings)
  }

  var body: some View {
    let updatesStore = store.scope(state: \.updates, action: \.updates)
    let repositories = store.repositories.repositories
    let customTitles = store.repositories.repositoryCustomTitles
    let selection = settingsStore.selection ?? .general
    let appLocale = Locale(identifier: settingsStore.effectiveLanguageAtLaunch.rawValue)

    NavigationSplitView(columnVisibility: $columnVisibility) {
      List(selection: $settingsStore.selection.sending(\.setSelection)) {
        Label("General", systemImage: "gearshape")
          .tag(SettingsSection.general)
        Label("Notifications", systemImage: "bell")
          .tag(SettingsSection.notifications)
        Label("Shortcuts", systemImage: "keyboard")
          .tag(SettingsSection.shortcuts)
        Label("Worktree", systemImage: "archivebox")
          .tag(SettingsSection.worktree)
        Label("Updates", systemImage: "arrow.down.circle")
          .tag(SettingsSection.updates)
        Label("GitHub", systemImage: "arrow.triangle.branch")
          .tag(SettingsSection.github)
        Label("Commands", systemImage: "command")
          .tag(SettingsSection.customCommands)
        Label("Remote Mirror", systemImage: "network")
          .tag(SettingsSection.remoteMirror)
        Label {
          HStack {
            Text("Sync")
            // Automatic sync is paused or waits for a conflict (docs-ai 102 S5).
            if store.autoSync.status.needsAttention {
              Spacer()
              Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
                .accessibilityLabel("Automatic sync needs attention")
            }
          }
        } icon: {
          Image(systemName: "arrow.triangle.2.circlepath")
            .accessibilityHidden(true)
        }
        .tag(SettingsSection.sync)
        Label("Advanced", systemImage: "gearshape.2")
          .tag(SettingsSection.advanced)

        Section("Agents") {
          Label("Display", systemImage: "display")
            .tag(SettingsSection.agentDisplay)
          Label("Profiles", systemImage: "person.crop.circle")
            .tag(SettingsSection.profiles)
          Label("CLI & Skills", systemImage: "terminal")
            .tag(SettingsSection.commandLineTool)
          if featureFlags.workflowUI {
            Label("Workflows", systemImage: "point.3.connected.trianglepath.dotted")
              .tag(SettingsSection.workflows)
          }
        }

        Section("Repositories") {
          // Sidebar order and groups, so the two lists read the same.
          ForEach(store.repositories.settingsRepositoryListItems()) { item in
            switch item {
            case .repository(let repositoryID):
              repositoryRow(repositoryID, in: repositories, customTitles: customTitles)
            case .group(_, let title, let repositoryIDs):
              // A quiet caption, not a row: no tag (cannot be selected) and no icon.
              Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.top, 4)
                .accessibilityAddTraits(.isHeader)
              ForEach(repositoryIDs, id: \.self) { repositoryID in
                repositoryRow(repositoryID, in: repositories, customTitles: customTitles)
                  .padding(.leading, 12)
              }
            }
          }
        }
      }
      .listStyle(.sidebar)
      .frame(minWidth: 220, maxHeight: .infinity)
      .navigationSplitViewColumnWidth(220)
    } detail: {
      switch selection {
      case .general:
        SettingsDetailView {
          AppearanceSettingsView(store: settingsStore)
            .navigationTitle("General")
        }
      case .notifications:
        SettingsDetailView {
          NotificationsSettingsView(store: settingsStore)
            .navigationTitle("Notifications")
        }
      case .shortcuts:
        SettingsDetailView {
          ShortcutsSettingsView(
            store: settingsStore,
            effectiveKeybindings: store.resolvedKeybindings,
            customCommands: store.selectedCustomCommands,
            islandHotKeyRegistrationFailures: store.repositories.activeAgents
              .islandHotKeyRegistrationFailures
          )
          .navigationTitle("Shortcuts")
        }
      case .worktree:
        SettingsDetailView {
          WorktreeSettingsView(store: settingsStore)
            .navigationTitle("Worktree")
        }
      case .updates:
        SettingsDetailView {
          UpdatesSettingsView(settingsStore: settingsStore, updatesStore: updatesStore)
            .navigationTitle("Updates")
        }
      case .advanced:
        SettingsDetailView {
          AdvancedSettingsView(store: settingsStore)
            .navigationTitle("Advanced")
        }
      case .github:
        SettingsDetailView {
          GithubSettingsView(store: settingsStore)
            .navigationTitle("GitHub")
        }
      case .customCommands:
        SettingsDetailView {
          if let globalCustomCommandsStore = settingsStore.scope(
            state: \.globalCustomCommands,
            action: \.globalCustomCommands
          ) {
            GlobalCustomCommandsView(store: globalCustomCommandsStore)
              .navigationTitle("Global Commands")
          } else {
            ProgressView()
              .frame(maxWidth: .infinity, maxHeight: .infinity)
          }
        }
      case .remoteMirror:
        SettingsDetailView {
          RemoteMirrorSettingsView(store: settingsStore)
            .navigationTitle("Remote Mirror")
        }
      case .sync:
        SettingsDetailView {
          if let syncStore = settingsStore.scope(state: \.sync, action: \.sync) {
            SyncSettingsView(store: syncStore)
              .navigationTitle("Sync")
          } else {
            ProgressView()
              .frame(maxWidth: .infinity, maxHeight: .infinity)
          }
        }
      case .agentDisplay:
        SettingsDetailView {
          AgentDisplaySettingsView(
            store: settingsStore,
            effectiveKeybindings: store.resolvedKeybindings,
            customCommands: store.selectedCustomCommands,
            islandHotKeyRegistrationFailures: store.repositories.activeAgents.islandHotKeyRegistrationFailures
          )
          .navigationTitle("Display")
        }
      case .profiles:
        SettingsDetailView {
          if let agentProfilesStore = settingsStore.scope(
            state: \.agentProfiles,
            action: \.agentProfiles
          ) {
            AgentProfilesSettingsView(store: agentProfilesStore)
          } else {
            ProgressView()
              .frame(maxWidth: .infinity, maxHeight: .infinity)
          }
        }
      case .workflows:
        SettingsDetailView {
          if featureFlags.workflowUI {
            if let workflowsStore = settingsStore.scope(state: \.workflows, action: \.workflows) {
              WorkflowsSettingsView(appLocale: appLocale, store: workflowsStore)
            } else {
              ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
          }
        }
      case .commandLineTool:
        SettingsDetailView {
          CommandLineToolSettingsView(store: settingsStore)
            .navigationTitle("CLI & Skills")
        }
      case .repository(let repositoryID):
        if let repository = repositories[id: repositoryID] {
          SettingsDetailView {
            if let repositorySettingsStore = settingsStore.scope(
              state: \.repositorySettings,
              action: \.repositorySettings
            ) {
              RepositorySettingsView(appLocale: appLocale, store: repositorySettingsStore)
                .id(repository.id)
                .navigationTitle(customTitles[repository.id] ?? repository.name)
            } else {
              // Settled placeholder while the scoped store is briefly nil (e.g. mid
              // repository switch), instead of `IfLetStore` flashing an empty pane.
              ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle(customTitles[repository.id] ?? repository.name)
            }
          }
        } else {
          SettingsDetailView {
            Text("Repository not found.")
              .foregroundStyle(.secondary)
              .frame(maxWidth: .infinity, alignment: .leading)
              .navigationTitle("Repositories")
          }
        }
      }
    }
    .navigationSplitViewStyle(.balanced)
    .alert($settingsStore.scope(state: \.alert, action: \.alert))
    .frame(minWidth: 800, minHeight: 600)
    .disabled(store.workflowStartFromSettings)
    .overlay {
      if featureFlags.workflowUI, store.workflowStartFromSettings,
        let workflowStartStore = store.scope(state: \.workflowStart, action: \.workflowStart.presented)
      {
        WorkflowStartOverlayView(store: workflowStartStore)
      }
    }
    .onDisappear {
      if store.workflowStartFromSettings {
        store.send(.workflowStart(.dismiss))
      }
    }
    .focusedSceneAction(\.closeSettingsWindowAction, enabled: true) {
      dismiss()
    }
  }

  @ViewBuilder
  private func repositoryRow(
    _ repositoryID: Repository.ID,
    in repositories: IdentifiedArrayOf<Repository>,
    customTitles: [Repository.ID: String]
  ) -> some View {
    if let repository = repositories[id: repositoryID] {
      RepoDisplayName(
        fallbackName: repository.name,
        customTitle: customTitles[repository.id]
      )
      .tag(SettingsSection.repository(repository.id))
    }
  }
}
