import SwiftUI

/// The Agent Profiles of one Mac (docs-ai 099 D3): the list, and the same sheets as New
/// Session for a new Profile and an edit.
struct MirrorHostProfilesView: View {
  let name: String
  @State private var model: MirrorHostProfilesModel
  @State private var editor: EditorRequest?

  private struct EditorRequest: Identifiable {
    let id = UUID()
    let start: MirrorProfileEditorModel.Start
  }

  init(name: String, channel: MirrorSetupChannel) {
    self.name = name
    _model = State(initialValue: MirrorHostProfilesModel(channel: channel))
  }

  var body: some View {
    List {
      switch model.loadState {
      case .loading:
        Section {
          HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Loading Agent Profiles…").foregroundStyle(.secondary)
          }
        }
      case .failed(let reason):
        Section {
          MirrorFailureLabel(text: reason)
          Button("Try Again") { Task { await model.load() } }
            .accessibilityIdentifier("host-profiles-retry")
            .help("Load the Agent Profiles of the Mac again")
        }
      case .loaded:
        Section {
          if model.profiles.isEmpty {
            Text("This Mac has no Agent Profile.").foregroundStyle(.secondary)
          }
          ForEach(model.profiles) { profile in
            Button {
              editor = EditorRequest(start: .edit(profile))
            } label: {
              ProfileRow(profile: profile)
            }
            // A Profile without a revision comes from a Mac that cannot change it.
            .disabled(profile.revision == nil)
            .accessibilityIdentifier("host-profile-\(profile.id)")
          }
        } footer: {
          Text("Delete, reorder and the other settings of a Profile are in Prowl on the Mac.")
        }
        Section {
          MirrorAddProfileButtons(model: model) { editor = EditorRequest(start: .new(duplicating: nil)) }
        }
        if let error = model.error {
          Section { MirrorFailureLabel(text: error) }
        }
      }
    }
    .navigationTitle(name)
    .navigationBarTitleDisplayMode(.inline)
    .refreshable { await model.load() }
    .task { await model.load() }
    .sheet(item: $editor) { request in
      MirrorProfileEditorView(
        model: MirrorProfileEditorModel(start: request.start, profiles: model.profiles, channel: model.channel)
      ) { _ in
        editor = nil
        Task { await model.load() }
      }
    }
  }

  private struct ProfileRow: View {
    let profile: MirrorLaunchProfile

    var body: some View {
      HStack(spacing: 10) {
        MirrorAgentIcon(agent: profile.runtime)
        VStack(alignment: .leading, spacing: 2) {
          Text(profile.name).foregroundStyle(.primary)
          Text(detail).font(.footnote).foregroundStyle(.secondary)
        }
        Spacer(minLength: 4)
        if profile.effectiveExecutionMode == MirrorProfileEditorModel.unrestrictedMode {
          Image(systemName: "exclamationmark.shield")
            .foregroundStyle(.orange)
            .accessibilityLabel("Unrestricted")
        }
      }
    }

    private var detail: String {
      guard profile.isAvailable else {
        return profile.enabled
          ? profile.availability.reason ?? String(localized: "Unavailable") : String(localized: "Disabled")
      }
      return [MirrorAgentIcon.displayName(for: profile.runtime), profile.model, profile.effort]
        .compactMap { $0 }.joined(separator: " · ")
    }
  }
}

/// "New Profile…", and one button for each agent that is installed on the Mac and has no
/// Profile: one tap adds a Profile with the defaults of that agent.
struct MirrorAddProfileButtons: View {
  let model: MirrorHostProfilesModel
  var onAdded: (MirrorLaunchProfile) -> Void = { _ in }
  let onNewProfile: () -> Void

  var body: some View {
    ForEach(model.runtimesWithoutProfile) { runtime in
      Button {
        Task { if let added = await model.addDefaultProfile(for: runtime) { onAdded(added) } }
      } label: {
        HStack {
          Label("Add \(runtime.name)", systemImage: "plus.circle")
          if model.adding == runtime.runtime {
            Spacer()
            ProgressView()
          }
        }
      }
      .disabled(model.adding != nil)
      .accessibilityIdentifier("add-profile-\(runtime.runtime)")
      .help("Add an Agent Profile for this agent with its defaults")
    }
    Button("New Profile…", systemImage: "plus", action: onNewProfile)
      .disabled(model.adding != nil)
      .accessibilityIdentifier("host-new-profile")
      .help("Create an Agent Profile on the Mac")
  }
}

/// The Agent Profiles section of Settings: one row for each Host entry. The page needs the
/// connection of that entry, so an entry that is not connected says so.
struct MirrorProfilesSection: View {
  let store: MirrorHostStore
  @Environment(MirrorHostSessions.self) private var sessions

  var body: some View {
    if !store.hosts.isEmpty {
      Section {
        ForEach(store.hosts) { host in
          let session = sessions.existing(for: host)
          if let session, session.status == .ready, session.supportsProfileEdit {
            NavigationLink {
              MirrorHostProfilesView(name: host.displayName, channel: session.setupChannel)
            } label: {
              Text(host.displayName)
            }
            .accessibilityIdentifier("host-profiles")
          } else {
            LabeledContent(
              host.displayName,
              value: session?.status == .ready
                ? String(localized: "Update Prowl on the Mac") : String(localized: "Not connected"))
          }
        }
      } header: {
        Text("Agent Profiles")
      } footer: {
        Text("Create and edit the Agent Profiles that a Mac starts sessions with.")
      }
    }
  }
}

/// The step after pairing that a Mac without a usable Agent Profile needs (docs-ai 099 D3).
/// It shows nothing while the Mac has a Profile that can start a session.
struct MirrorMissingProfileStep: View {
  @State private var model: MirrorHostProfilesModel
  @State private var showsEditor = false

  init(channel: MirrorSetupChannel) {
    _model = State(initialValue: MirrorHostProfilesModel(channel: channel, alwaysLoadsRuntimes: false))
  }

  var body: some View {
    VStack(spacing: 8) {
      if case .failed(let reason) = model.loadState {
        // The Profiles are not known. The step stays, with the reason and a way to ask again:
        // nothing else on this screen starts this read again.
        MirrorFailureLabel(text: reason).font(.footnote)
        Button("Try Again", systemImage: "arrow.clockwise") { Task { await model.load() } }
          .buttonStyle(.bordered)
          .accessibilityIdentifier("missing-profile-retry")
          .help("Load the Agent Profiles of the Mac again")
      } else if model.hasNoUsableProfile {
        Text("This Mac has no Agent Profile that can start a session.")
          .font(.footnote).foregroundStyle(.secondary)
          .accessibilityIdentifier("missing-profile-step")
        MirrorAddProfileButtons(model: model) { showsEditor = true }
          .buttonStyle(.bordered)
      }
      if let error = model.error {
        MirrorFailureLabel(text: error).font(.footnote)
          .accessibilityIdentifier("missing-profile-error")
      }
    }
    .task { await model.load() }
    .sheet(isPresented: $showsEditor) {
      MirrorProfileEditorView(
        model: MirrorProfileEditorModel(start: .new(duplicating: nil), profiles: model.profiles, channel: model.channel)
      ) { _ in
        showsEditor = false
        Task { await model.load() }
      }
    }
  }
}
