import ComposableArchitecture
import SwiftUI

/// The form of New Mission (docs-ai 103.045).
struct NewMissionView: View {
  @Bindable var store: StoreOf<NewMissionFeature>
  @FocusState private var isTextFocused: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      VStack(alignment: .leading, spacing: 4) {
        Text(store.retryID == nil ? "New Mission" : "Edit and Retry")
          .font(.title3)
        introduction
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      requestField
      if let user = store.worktreeUser {
        Text("The Mission “\(user)” uses this worktree. Close it first, or let a coordinator decide.")
          .foregroundStyle(.red)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("new-mission-in-use")
      }
      if store.profiles.isEmpty {
        // A Profile that cannot be the coordinator can still be a lead.
        place
        missingProfile
      } else {
        options
      }
      notes
      if store.endOfPause != nil { pause }
      if let failure = store.failure {
        Text(verbatim: failure)
          .foregroundStyle(.red)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("new-mission-failure")
      }
      HStack {
        Spacer()
        Button("Cancel") { store.send(.cancelTapped) }
          .keyboardShortcut(.cancelAction)
          .disabled(store.isStarting)
          .help("Close the form (Esc)")
        Button("Start") { store.send(.startTapped) }
          .keyboardShortcut(.return, modifiers: .command)
          .buttonStyle(.borderedProminent)
          .disabled(!store.canStart)
          .help(store.leadWorktree == nil ? "Start the coordinator (⌘Return)" : "Start the Mission (⌘Return)")
          .accessibilityIdentifier("new-mission-start")
      }
    }
    .padding(20)
    .frame(width: 520)
    .interactiveDismissDisabled(store.isStarting)
    .onAppear { isTextFocused = true }
    .task(id: store.profile) { await store.send(.profileShown).finish() }
    .task(id: store.codexProfiles) { await store.send(.codexProfilesShown).finish() }
  }

  private var introduction: Text {
    guard let worktree = store.leadWorktree else {
      return Text("A coordinator splits your text into Missions and chooses where each one works.")
    }
    return Text("One Mission starts in “\(worktree.name)”. Its lead gets your text, and no coordinator starts.")
  }

  private var requestField: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("What do you want done?")
        .font(.callout.weight(.semibold))
      TextEditor(text: $store.text)
        .font(.body)
        .scrollContentBackground(.hidden)
        .padding(6)
        .frame(height: 130)
        .background(.background, in: .rect(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
        .focused($isTextFocused)
        .accessibilityLabel("What do you want done?")
        .accessibilityIdentifier("new-mission-text")
    }
  }

  @ViewBuilder private var place: some View {
    if let worktree = store.currentWorktree {
      Picker("Where", selection: $store.usesCurrentWorktree) {
        Text("Let the Coordinator Decide").tag(false)
        Text("Only “\(worktree.shortName)”").tag(true)
      }
      .fixedSize()
      .help("Let a coordinator choose the worktrees, or start one Mission in the worktree that you look at")
      .accessibilityIdentifier("new-mission-place")
    }
  }

  private var options: some View {
    DisclosureGroup(isExpanded: $store.showsOptions) {
      VStack(alignment: .leading, spacing: 12) {
        place
        Picker(store.leadWorktree == nil ? "Coordinator" : "Lead", selection: profileSelection) {
          ForEach(store.profiles) { profile in
            Text(verbatim: profile.name).tag(Optional(profile.id))
          }
        }
        .fixedSize()
        .help(
          store.leadWorktree == nil ? "The Agent Profile of the coordinator" : "The Agent Profile of the lead"
        )
        .accessibilityIdentifier("new-mission-profile")
        if store.leadWorktree == nil {
          if !store.repositories.isEmpty {
            repositories
          } else if store.hasNoRepository {
            Text("The repositories for this request are not in Prowl. Add one first.")
              .font(.callout)
              .foregroundStyle(.red)
              .fixedSize(horizontal: false, vertical: true)
          }
          missionProfiles
        }
      }
      .padding(.top, 8)
      .frame(maxWidth: .infinity, alignment: .leading)
    } label: {
      HStack(spacing: 8) {
        Text("Options")
        if !store.showsOptions {
          Text(verbatim: optionsSummary)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
        }
      }
    }
    .accessibilityIdentifier("new-mission-options")
  }

  private var profileSelection: Binding<UUID?> {
    Binding {
      store.profile?.id
    } set: {
      store.send(.profileChosen($0))
    }
  }

  private var repositories: some View {
    checklist(
      "The Missions can work in", height: CGFloat(store.repositories.count) * 21, isEmpty: store.hasNoRepository
    ) {
      ForEach(store.repositories) { repository in
        Toggle(isOn: isSelected(repository.id)) {
          Text(verbatim: repository.name)
            .lineLimit(1)
            .truncationMode(.middle)
        }
        .help(Text(verbatim: repository.id))
      }
    }
  }

  private var missionProfiles: some View {
    checklist("The Missions can use", height: profilesHeight, isEmpty: store.hasNoProfile) {
      ForEach(store.missionProfiles) { profile in
        Toggle(
          isOn: Binding {
            store.state.isPermitted(profile)
          } set: { _ in
            store.send(.missionProfileToggled(profile.id))
          }
        ) {
          VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
              Text(verbatim: profile.name)
                .truncationMode(.middle)
              Text(verbatim: [profile.model, profile.reasoningEffort].compactMap(\.self).joined(separator: " · "))
                .foregroundStyle(.secondary)
            }
            if let summary = profile.descriptionSummary {
              Text(verbatim: summary)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
          .lineLimit(1)
        }
        .help(
          profile.descriptionSummary == nil
            ? Text("Let the coordinator use this Agent Profile for a member")
            : Text(verbatim: profile.description ?? "")
        )
      }
    }
    .accessibilityIdentifier("new-mission-profiles")
  }

  private var profilesHeight: CGFloat {
    store.missionProfiles.reduce(0) { $0 + ($1.descriptionSummary == nil ? 21 : 36) }
  }

  private func checklist(
    _ title: LocalizedStringKey, height: CGFloat, isEmpty: Bool, @ViewBuilder rows: () -> some View
  ) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title)
      ScrollView {
        VStack(alignment: .leading, spacing: 4, content: rows)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(8)
      }
      .frame(height: min(height + 16, 150))
      .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
      if isEmpty {
        Text("Select at least one.")
          .font(.callout)
          .foregroundStyle(.red)
      }
    }
  }

  private func isSelected(_ id: String) -> Binding<Bool> {
    Binding {
      !store.excluded.contains(id)
    } set: { _ in
      store.send(.repositoryToggled(id))
    }
  }

  private var optionsSummary: String {
    if let worktree = store.leadWorktree {
      return [store.profile?.name, worktree.name].compactMap(\.self).joined(separator: " · ")
    }
    let count = store.repositories.count - store.excluded.count
    let all = store.repositories.count
    let places =
      store.hasNoRepository
      ? String(localized: "No repository")
      : count == all ? String(localized: "All repositories") : String(localized: "\(count) of \(all) repositories")
    return [store.profile?.name, places, profilesSummary].compactMap(\.self).joined(separator: " · ")
  }

  /// Only with a limit, because the line is short.
  private var profilesSummary: String? {
    guard store.permittedProfiles != nil else { return nil }
    let permitted = store.missionProfiles.filter(store.state.isPermitted).count
    return String(localized: "\(permitted) of \(store.missionProfiles.count) profiles")
  }

  private var missingProfile: some View {
    notice(
      store.leadWorktree == nil
        ? Text(
          """
          No Agent Profile can be the coordinator. Enable or add one for an agent whose sessions Prowl can continue, \
          such as Claude Code or Codex.
          """)
        : Text("No Agent Profile is enabled. Enable or add one.")
    ) {
      Button("Open Settings") { store.send(.settingsTapped) }
        .help("Open Agent Profiles in Settings")
        .accessibilityIdentifier("new-mission-settings")
    }
  }

  private var pause: some View {
    notice(Text("All Missions are paused, so none can start.")) {
      Button("Resume All") { store.send(.resumeAllTapped) }
        .help("End the pause of all Missions. A Mission with its own pause stays paused.")
        .accessibilityIdentifier("new-mission-resume-all")
    }
  }

  private func notice(_ text: Text, @ViewBuilder button: () -> some View) -> some View {
    HStack(spacing: 10) {
      Image(systemName: "exclamationmark.triangle")
        .foregroundStyle(.orange)
        .accessibilityHidden(true)
      text
        .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 0)
      button()
        .fixedSize()
    }
    .padding(10)
    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
  }

  @ViewBuilder private var notes: some View {
    let trust = store.asksTrust ? store.profile?.runtime : nil
    if trust != nil || store.lacksNetwork {
      VStack(alignment: .leading, spacing: 4) {
        if let trust {
          let name = AgentRuntimeAdapterRegistry.displayName(for: trust)
          if store.leadWorktree == nil {
            Text("\(name) may first ask if you trust the folder of the coordinator. Answer in its pane.")
          } else {
            Text("\(name) may first ask if you trust this folder. Answer in its pane.")
          }
        }
        if store.lacksNetwork {
          Text(
            """
            Codex has no network access here. Installing dependencies, git push and gh will fail. To permit them, \
            allow network access in Codex.
            """)
        }
      }
      .font(.callout)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
    }
  }
}
