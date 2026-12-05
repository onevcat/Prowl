import SwiftUI

/// The projects of one Mac (docs-ai 099 D3): the list, and the same Add Project sheet as New
/// Session.
struct MirrorHostProjectsView: View {
  let name: String
  @State private var model: MirrorHostProjectsModel
  @State private var addsProject = false

  init(name: String, channel: MirrorSetupChannel) {
    self.name = name
    _model = State(initialValue: MirrorHostProjectsModel(channel: channel))
  }

  var body: some View {
    List {
      switch model.loadState {
      case .loading:
        Section {
          HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Loading projects…").foregroundStyle(.secondary)
          }
        }
      case .failed(let reason):
        Section {
          MirrorFailureLabel(text: reason)
          Button("Try Again") { Task { await model.load() } }
            .accessibilityIdentifier("host-projects-retry")
            .help("Load the projects of the Mac again")
        }
      case .loaded:
        Section {
          if model.projects.isEmpty {
            Text("This Mac has no project.").foregroundStyle(.secondary)
          }
          ForEach(model.projects) { project in
            ProjectRow(project: project)
              .accessibilityElement(children: .combine)
              .accessibilityIdentifier("host-project-\(project.name)")
          }
        } footer: {
          Text("Remove a project, and manage its worktrees, in Prowl on the Mac.")
        }
        Section {
          Button("Add Project…", systemImage: "plus") { addsProject = true }
            .accessibilityIdentifier("host-add-project")
            .help("Add a folder on the Mac as a project")
        }
        if let problem = model.problem {
          Section { MirrorFailureLabel(text: problem) }
            .accessibilityIdentifier("host-projects-problem")
        }
      }
    }
    .navigationTitle(name)
    .navigationBarTitleDisplayMode(.inline)
    .refreshable { await model.load() }
    .task { await model.load() }
    .sheet(isPresented: $addsProject) {
      MirrorAddProjectView(
        model: MirrorAddProjectModel(knownRoots: model.rootsOnTheMac, channel: model.channel), use: .setup
      ) { added in
        addsProject = false
        Task { await model.finish(added) }
      }
    }
  }

  private struct ProjectRow: View {
    let project: MirrorHostProjectsModel.Project

    var body: some View {
      HStack(spacing: 10) {
        Image(systemName: "folder").foregroundStyle(.secondary)
        VStack(alignment: .leading, spacing: 2) {
          Text(project.name)
          // Two projects can have the same name in different folders.
          Text(project.host.map { "\($0.label) · \(project.root)" } ?? project.root)
            .font(.footnote).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
        }
        Spacer(minLength: 4)
        if project.worktreeCount > 1 {
          Text("\(project.worktreeCount) worktrees").font(.footnote).foregroundStyle(.secondary)
        }
      }
    }
  }
}

/// The Projects section of Settings: one row for each Host entry, as the Agent Profiles
/// section. The page needs the connection of that entry, so an entry that is not connected
/// says so.
struct MirrorProjectsSection: View {
  let store: MirrorHostStore
  @Environment(MirrorHostSessions.self) private var sessions

  var body: some View {
    if !store.hosts.isEmpty {
      Section {
        ForEach(store.hosts) { host in
          let session = sessions.existing(for: host)
          if let session, session.status == .ready, session.supportsProjectAdd {
            NavigationLink {
              MirrorHostProjectsView(name: host.displayName, channel: session.setupChannel)
            } label: {
              Text(host.displayName)
            }
            .accessibilityIdentifier("host-projects")
          } else {
            LabeledContent(
              host.displayName,
              value: session?.status == .ready
                ? String(localized: "Update Prowl on the Mac") : String(localized: "Not connected"))
          }
        }
      } header: {
        Text("Projects")
      } footer: {
        Text("See the projects of a Mac, and add a folder on the Mac as a project.")
      }
    }
  }
}

/// The step after pairing that a Mac without a project needs (docs-ai 099 D3). It shows
/// nothing while the Mac has a project.
struct MirrorMissingProjectStep: View {
  @State private var model: MirrorHostProjectsModel
  @State private var addsProject = false

  init(channel: MirrorSetupChannel) {
    _model = State(initialValue: MirrorHostProjectsModel(channel: channel))
  }

  var body: some View {
    VStack(spacing: 8) {
      if case .failed(let reason) = model.loadState {
        // The projects are not known. The step stays, with the reason and a way to ask again:
        // nothing else on this screen starts this read again.
        MirrorFailureLabel(text: reason).font(.footnote)
        Button("Try Again", systemImage: "arrow.clockwise") { Task { await model.load() } }
          .buttonStyle(.bordered)
          .accessibilityIdentifier("missing-project-retry")
          .help("Load the projects of the Mac again")
      } else if model.hasNoProject {
        Text("This Mac has no project to start a session in.")
          .font(.footnote).foregroundStyle(.secondary)
          .accessibilityIdentifier("missing-project-step")
        Button("Add Project…", systemImage: "folder.badge.plus") { addsProject = true }
          .buttonStyle(.bordered)
          .accessibilityIdentifier("missing-project-add")
          .help("Add a folder on the Mac as a project from this device")
      }
      if let problem = model.problem {
        MirrorFailureLabel(text: problem).font(.footnote)
          .accessibilityIdentifier("missing-project-problem")
      }
    }
    .task { await model.load() }
    .sheet(isPresented: $addsProject) {
      MirrorAddProjectView(
        model: MirrorAddProjectModel(knownRoots: model.rootsOnTheMac, channel: model.channel), use: .setup
      ) { added in
        addsProject = false
        Task { await model.finish(added) }
      }
    }
  }
}
