import SwiftUI

/// The sheet that adds a folder on the Mac as a project (docs-ai 099): Suggested first, then
/// Browse (one folder level for each screen, or a pasted path), then Confirm.
struct MirrorAddProjectView: View {
  @Environment(\.dismiss) private var dismiss
  @State private var model: MirrorAddProjectModel
  @State private var route: [Route] = []
  @State private var adding: Task<Void, Never>?
  @State private var opening: Task<Void, Never>?
  @State private var pastedText = ""
  @State private var pasteRefused = false
  /// Why a folder did not open, for the alert on the screen that asked.
  @State private var openFailure: MirrorAddProjectModel.OpenFailure?
  private let use: Use
  let onAdded: (MirrorAddProjectModel.Added) -> Void

  /// Where the sheet is open. It decides what Confirm offers for a project that the Mac
  /// already has.
  enum Use {
    /// New Session: the project becomes its selection.
    case newSession
    /// The management page and the first steps after pairing: nothing is selected, so
    /// Confirm only says that the Mac has the project.
    case setup
  }

  private enum Route: Hashable {
    /// A folder listing; nil is the home folder.
    case folder(String?)
    case confirm(String)
  }

  init(
    model: MirrorAddProjectModel, use: Use = .newSession,
    onAdded: @escaping (MirrorAddProjectModel.Added) -> Void
  ) {
    _model = State(initialValue: model)
    self.use = use
    self.onAdded = onAdded
  }

  var body: some View {
    NavigationStack(path: $route) {
      suggested
        .navigationTitle("Add Project")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("Cancel") { dismiss() }
              .accessibilityIdentifier("add-project-cancel")
              .help("Close without adding a project")
          }
        }
        .navigationDestination(for: Route.self) { route in
          switch route {
          case .folder(let path): folderScreen(path)
          case .confirm(let path): confirmScreen(path)
          }
        }
    }
    // An add that waits for the Mac finishes or fails on this screen.
    .interactiveDismissDisabled(model.isAdding)
    .onDisappear {
      adding?.cancel()
      opening?.cancel()
    }
    // An open belongs to the screen that asked: after the person went elsewhere, its
    // answer neither moves the stack nor shows an alert.
    .onChange(of: route) {
      opening?.cancel()
      model.abandonOpen()
    }
    // A folder that the Mac could not read: the person stays where they are.
    .alert(
      openFailure?.title ?? "",
      isPresented: Binding(
        get: { openFailure != nil },
        set: { if !$0 { openFailure = nil } }
      ),
      presenting: openFailure
    ) { _ in
      Button("OK") {}
        .accessibilityIdentifier("add-project-open-failure-ok")
    } message: { failure in
      Text(failure.message)
    }
  }

  // MARK: - Suggested

  private var suggested: some View {
    List {
      Section {
        switch model.suggestions {
        case nil, .loading?:
          progress("Looking for repositories next to your projects…")
        case .failed(let reason)?:
          failure(reason, retry: { await model.loadSuggestions() })
        case .loaded(let suggestions)? where suggestions.isEmpty:
          Text("No other Git repositories are in the folders of your projects. Browse the Mac, or paste a path.")
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("add-project-no-suggestions")
        case .loaded(let suggestions)?:
          ForEach(suggestions) { suggestion in
            NavigationLink(value: Route.confirm(suggestion.path)) {
              VStack(alignment: .leading, spacing: 2) {
                Label(suggestion.name, systemImage: "arrow.triangle.branch")
                Text(suggestion.parentPath).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                  .truncationMode(.head)
              }
            }
            .accessibilityIdentifier("add-project-suggestion-\(suggestion.name)")
          }
        }
      } header: {
        Text("Suggested")
      } footer: {
        Text("Git repositories in the folders that hold the projects of this Mac.")
      }
      Section {
        NavigationLink(value: Route.folder(nil)) {
          Label("Browse Folders on the Mac", systemImage: "folder")
        }
        .accessibilityIdentifier("add-project-browse")
      }
    }
    .task { if model.suggestions == nil { await model.loadSuggestions() } }
    .refreshable { await model.loadSuggestions() }
  }

  // MARK: - Browse

  private func folderScreen(_ path: String?) -> some View {
    List {
      if path == nil {
        Section {
          HStack {
            TextField("/Users/me/Projects/app", text: $pastedText)
              .textInputAutocapitalization(.never)
              .autocorrectionDisabled()
              .keyboardType(.URL)
              .submitLabel(.go)
              .onSubmit(openPastedPath)
              .accessibilityIdentifier("add-project-path")
            Button("Open", action: openPastedPath)
              .disabled(pastedText.trimmingCharacters(in: .whitespaces).isEmpty || model.openingPath != nil)
              .accessibilityIdentifier("add-project-open-path")
              .help("Show the project that this folder makes")
          }
        } header: {
          Text("Path on the Mac")
        } footer: {
          if pasteRefused { Text("Enter a full path that starts with / or ~/.") }
        }
        if !model.quickLinks.isEmpty {
          Section("Near Your Projects") {
            // The folder of a project can be a protected one (`~/Documents`).
            ForEach(model.quickLinks, id: \.self) { link in
              openingRow(link, systemImage: "folder", path: link)
            }
          }
        }
      }
      switch model.folders[path] {
      case nil, .loading?:
        progress("Reading the folder on the Mac…")
      case .failed(let reason)?:
        failure(reason, retry: { await model.loadFolder(path) })
      case .loaded(let folder)?:
        folderSections(folder)
      }
    }
    .navigationTitle(title(of: path))
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      if case .loaded(let folder)? = model.folders[path] {
        ToolbarItem(placement: .primaryAction) {
          Button("Use Folder") { route.append(.confirm(folder.path)) }
            .accessibilityIdentifier("add-project-use-folder")
            .help("Add this folder as a project")
        }
      }
    }
    .task(id: path) { if model.folders[path] == nil { await model.loadFolder(path) } }
    .refreshable { await model.loadFolder(path) }
  }

  @ViewBuilder private func folderSections(_ folder: MirrorAddProjectModel.Folder) -> some View {
    if let parent = folder.parentPath {
      Section {
        // The folder above a project in a protected location is protected too.
        openingRow(String(localized: "Enclosing Folder"), systemImage: "arrow.turn.left.up", path: parent)
          .accessibilityIdentifier("add-project-enclosing-folder")
      }
    }
    // Hidden folders are rarely projects; a pasted path still opens one.
    let entries = folder.entries.filter { !$0.isHidden }
    Section {
      if entries.isEmpty {
        Text("No subfolders.").foregroundStyle(.secondary)
      }
      ForEach(entries) { entry in entryRow(entry) }
    } header: {
      Text(folder.path).textCase(nil).lineLimit(1).truncationMode(.head)
    } footer: {
      if folder.omittedCount > 0 {
        Text("\(folder.omittedCount) more folders are not shown. Paste a path to open one.")
      }
    }
  }

  @ViewBuilder private func entryRow(_ entry: MirrorAddProjectModel.Entry) -> some View {
    if entry.needsMac {
      // macOS protects the folder, and the listing did not look inside. The Mac tries it
      // now: the next screen opens only when the Mac could list the folder.
      openingRow(entry.name, systemImage: "folder", path: entry.path)
        .accessibilityIdentifier("add-project-protected-\(entry.name)")
    } else if !entry.isAccessible {
      entryLabel(entry, systemImage: "folder.badge.minus", detail: String(localized: "No access"))
        .foregroundStyle(.secondary)
    } else if entry.isRepository || entry.alreadyAdded {
      NavigationLink(value: Route.confirm(entry.path)) {
        entryLabel(
          entry, systemImage: entry.isRepository ? "arrow.triangle.branch" : "folder",
          detail: entry.alreadyAdded ? String(localized: "Added") : nil)
      }
    } else {
      NavigationLink(value: Route.folder(entry.path)) {
        entryLabel(entry, systemImage: "folder", detail: nil)
      }
    }
  }

  private func entryLabel(_ entry: MirrorAddProjectModel.Entry, systemImage: String, detail: String?) -> some View {
    HStack {
      Label(entry.name, systemImage: systemImage)
      Spacer()
      if let detail { Text(detail).font(.footnote).foregroundStyle(.secondary) }
    }
  }

  /// A row for a folder that the Mac may not be able to read: a tap asks the Mac to list it,
  /// and the next screen opens only when the listing arrived.
  private func openingRow(_ title: String, systemImage: String, path: String) -> some View {
    Button {
      open(.folder(path)) { await model.open(path) }
    } label: {
      HStack {
        // The row reads as the folders next to it: the name in the text colour, and only
        // the icon in the tint.
        Label {
          Text(title).foregroundStyle(Color.primary).lineLimit(1).truncationMode(.head)
        } icon: {
          Image(systemName: systemImage)
        }
        Spacer()
        if model.openingPath == path {
          ProgressView().controlSize(.small)
        } else {
          Image(systemName: "chevron.forward").font(.footnote.weight(.semibold))
            .foregroundStyle(Color(.tertiaryLabel))
        }
      }
      .contentShape(Rectangle())
    }
    .disabled(model.openingPath != nil)
    .help("Ask the Mac to open this folder")
  }

  /// Asks the Mac first and goes to `destination` when it answered. The answer counts only
  /// while the person is on the screen that asked.
  private func open(_ destination: Route, _ request: @escaping () async -> MirrorAddProjectModel.Opening) {
    opening?.cancel()
    let origin = route
    opening = Task {
      let result = await request()
      guard !Task.isCancelled, route == origin else { return }
      switch result {
      case .listed: route.append(destination)
      case .failed(let failure): openFailure = failure
      case .abandoned: break
      }
    }
  }

  private func openPastedPath() {
    guard let path = model.pastedPath(pastedText) else {
      pasteRefused = true
      return
    }
    pasteRefused = false
    // A protected folder that the Mac cannot read says so here, not on Confirm.
    open(.confirm(path)) { await model.openPasted(path) }
  }

  private func title(of path: String?) -> String {
    guard let path else { return String(localized: "Home") }
    return MirrorAddProjectModel.name(of: path)
  }

  // MARK: - Confirm

  private func confirmScreen(_ path: String) -> some View {
    Form {
      switch model.confirmedPath == path ? model.confirmation : nil {
      case nil, .resolving?:
        progress("Asking the Mac about this folder…")
      case .failed(let reason)?:
        failure(reason, retry: { await model.resolve(path) })
      case .needsMac(let protected)?:
        Section {
          Label(protected.title, systemImage: "lock")
            .accessibilityIdentifier("add-project-needs-mac")
          if protected.reason != .notTried {
            Button("Try Again") { Task { await model.resolve(path) } }
              .accessibilityIdentifier("add-project-retry")
              .help("Ask the Mac again")
          }
        } footer: {
          Text(protected.message)
        }
      case .resolved(let project)?:
        projectSection(project, path: path)
      }
      if let notice = model.notice {
        Section { Label(notice, systemImage: "arrow.triangle.2.circlepath").foregroundStyle(.orange) }
          .accessibilityIdentifier("add-project-notice")
      }
      if let error = model.error {
        Section { MirrorFailureLabel(text: error).textSelection(.enabled) }
          .accessibilityIdentifier("add-project-error")
      }
    }
    .navigationTitle("Confirm Project")
    .navigationBarTitleDisplayMode(.inline)
    // An add that waits for the Mac finishes or fails on this screen.
    .navigationBarBackButtonHidden(model.isAdding)
    .toolbar {
      ToolbarItem(placement: .confirmationAction) {
        if model.isAdding {
          ProgressView()
        } else if alreadyAdded, use == .setup {
          // Nothing to add and nothing to select: the sheet closes, and the Mac is not asked.
          Button("Done") { dismiss() }
            .disabled(model.confirmedPath != path)
            .accessibilityIdentifier("add-project-add")
            .help("Close; the Mac already has this project")
        } else {
          Button(alreadyAdded ? "Select" : "Add") { add() }
            .disabled(!model.canAdd || model.confirmedPath != path)
            .accessibilityIdentifier("add-project-add")
            .help(
              use == .newSession
                ? "Add this project on the Mac and select it in New Session" : "Add this project on the Mac")
        }
      }
    }
    .task(id: path) {
      if model.confirmedPath != path || model.confirmation == nil { await model.resolve(path) }
    }
  }

  private var alreadyAdded: Bool {
    if case .resolved(let project)? = model.confirmation { return project.alreadyAdded }
    return false
  }

  @ViewBuilder private func projectSection(_ project: MirrorAddProjectModel.Project, path: String) -> some View {
    Section {
      LabeledContent("Name", value: project.name)
        .accessibilityIdentifier("add-project-name")
      LabeledContent("Kind", value: project.isRepository ? String(localized: "Git repository") : String(localized: "Folder"))
      if let parent = model.parentPathIfTheNameIsTaken(project) {
        // New Session already lists a project with this name.
        LabeledContent("In Folder", value: parent)
      }
      VStack(alignment: .leading, spacing: 2) {
        Text("Location")
        Text(project.root).font(.footnote.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
      }
    } footer: {
      VStack(alignment: .leading, spacing: 6) {
        if project.isRepository, !MirrorAddProjectModel.samePath(path, project.root) {
          Text("This folder is in a Git repository. Prowl adds the whole repository.")
        }
        if !project.alreadyAdded {
          Text("Prowl on the Mac adds the project in the background and shows that this device added it.")
        } else if use == .newSession {
          Text("The Mac already has this project. Select it to start a session there.")
        } else {
          Text("The Mac already has this project.").accessibilityIdentifier("add-project-already-added")
        }
      }
    }
  }

  private func add() {
    adding?.cancel()
    adding = Task {
      guard let added = await model.add() else { return }
      onAdded(added)
    }
  }

  // MARK: - States

  private func progress(_ text: LocalizedStringKey) -> some View {
    HStack(spacing: 8) {
      ProgressView().controlSize(.small)
      Text(text).foregroundStyle(.secondary)
    }
  }

  private func failure(_ reason: String, retry: @escaping () async -> Void) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      MirrorFailureLabel(text: reason)
      Button("Try Again") { Task { await retry() } }
        .accessibilityIdentifier("add-project-retry")
        .help("Ask the Mac again")
    }
  }
}
