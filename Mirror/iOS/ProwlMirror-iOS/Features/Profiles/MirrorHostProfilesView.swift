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
          MirrorAddProfileButton { editor = EditorRequest(start: .new(duplicating: nil)) }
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
          Text(profile.name)
          Text(detail).font(.footnote).foregroundStyle(Color.secondary)
        }
        Spacer(minLength: 4)
      }
      // The row is a button, and a button gives its label the tint. A list of Profiles
      // reads as content, so the row keeps the text colours of a plain row.
      .foregroundStyle(Color.primary)
      .contentShape(Rectangle())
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

/// "Add Profile…": opens the sheet that chooses an agent and edits the new Profile. The Mac
/// stores nothing until the person saves there.
struct MirrorAddProfileButton: View {
  let action: () -> Void

  var body: some View {
    Button("Add Profile…", systemImage: "plus", action: action)
      .accessibilityIdentifier("host-add-profile")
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
    _model = State(initialValue: MirrorHostProfilesModel(channel: channel))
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
        MirrorAddProfileButton { showsEditor = true }
          .buttonStyle(.bordered)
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
