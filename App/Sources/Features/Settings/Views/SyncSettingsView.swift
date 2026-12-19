import ComposableArchitecture
import ProwlCLIShared
import SwiftUI

/// Settings › Sync (docs-ai 102 S4). Each block leads with what it means for the user, and puts
/// the detail in secondary text under it.
struct SyncSettingsView: View {
  @Bindable var store: StoreOf<SyncSettingsFeature>
  @State private var showsOptions = false
  @Environment(\.controlActiveState) private var controlActiveState

  var body: some View {
    NavigationStack(path: $store.profilePath) {
      syncForm
        .navigationTitle("Sync")
        .modifier(SyncPresentations(store: store, isVisible: store.profilePath.isEmpty))
        .navigationDestination(for: UUID.self) { id in
          Group {
            if let profile = store.syncProfiles.first(where: { $0.id == id }) {
              profileDetail(profile)
            } else {
              ContentUnavailableView("Profile Unavailable", systemImage: "person.crop.circle.badge.questionmark")
            }
          }
          .modifier(SyncPresentations(store: store, isVisible: store.profilePath.last == id))
        }
    }
    .task { store.send(.task) }
    .onDisappear { store.send(.pageDisappeared) }
  }

  private var syncForm: some View {
    Form {
      if let failure = store.failure, failure.conflict == nil {
        failureSection(failure)
      }
      if let conflict = store.conflict {
        conflictSection(conflict)
      }

      if let loadFailure = store.loadFailure {
        loadFailureSection(loadFailure)
      }

      switch store.status?.state {
      case nil:
        if store.loadFailure == nil {
          Section {
            HStack(spacing: 8) {
              ProgressView().controlSize(.small)
              Text("Checking…").foregroundStyle(.secondary)
            }
          }
        }
      case .notSetUp, .notConnected:
        if store.hasUnfinishedGitWork { unfinishedGitWorkSection }
        introSection
        connectSection
      case .connected:
        if store.automaticSyncNeedsAttention { automaticPauseSection(store.automaticPause) }
        if store.conflict == nil, store.hasUnfinishedGitWork { unfinishedGitWorkSection }
        if store.conflict == nil { stateSection }
        Section { automaticSyncToggle }
        if !store.syncProfiles.isEmpty { profileFilesSection }
        repositorySection
        stopSection
      }
    }
    .formStyle(.grouped)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }

  // MARK: - Not connected

  private var introSection: some View {
    Section {
      SyncHeadline(
        title: "Use the same settings on all your Macs",
        detail: String(
          localized: """
            Prowl keeps your Agent Profiles, custom commands and workflows in a private Git repository. \
            The values of environment variables and your agent sign-ins stay on this Mac.
            """),
        systemImage: "arrow.triangle.2.circlepath")
    }
  }

  @ViewBuilder private var connectSection: some View {
    Section {
      Picker(selection: $store.remoteMode) {
        Text("Use a repository I have").tag(SyncSettingsFeature.RemoteMode.url)
        Text("Create a new one on GitHub").tag(SyncSettingsFeature.RemoteMode.create)
      } label: {
        Text("Repository")
        Text("Make sure that it is private: it holds your settings. Prowl can check this only on GitHub.")
      }
      .pickerStyle(.radioGroup)
      .disabled(store.isBusy)

      switch store.remoteMode {
      case .url:
        TextField(text: $store.remoteURL, prompt: Text(verbatim: "git@github.com:you/prowl-settings.git")) {
          Text("Repository address")
          Text("The SSH or HTTPS address that you would give to git clone.")
        }
        .help("The address of a private Git repository")
        .disabled(store.isBusy)
      case .create:
        TextField(text: $store.repositoryName) {
          Text("Repository name")
          Text(
            store.gitHubSignedIn
              ? "Prowl uses your private GitHub repository with this name, or creates it."
              : "Install the GitHub CLI and run gh auth login to create a repository from here.")
        }
        .help("The name of the private GitHub repository")
        .disabled(store.isBusy)
      }

      DisclosureGroup("Options", isExpanded: $showsOptions) {
        TextField(text: $store.branch, prompt: Text("Default branch")) {
          Text("Branch")
          Text("Leave empty to use the repository's default branch.")
        }
        .help("The branch that holds your settings")
        .disabled(store.isBusy)
      }

      HStack(alignment: .firstTextBaseline) {
        if let progress = Self.progressText(store.operation) {
          ProgressView().controlSize(.small)
          Text(progress).foregroundStyle(.secondary)
        } else {
          Text("Connect sends this Mac's settings to the repository right away, or merges them with the ones there.")
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        Spacer()
        if store.operation == .connecting || store.operation == .syncing(.sync) {
          Button("Cancel") { store.send(.cancelTapped) }
            .help("Stop connecting. A step that already finished stays.")
        }
        Button("Connect") { store.send(.connectTapped) }
          .disabled(!store.canConnect)
          .keyboardShortcut(.defaultAction)
          .help("Connect this Mac to the repository and sync for the first time")
      }
    } header: {
      Text("Connect")
    } footer: {
      if store.status?.state == .notConnected {
        Text("The settings folder already is a Git repository. Connect uses it as it is.")
          .foregroundStyle(.secondary)
      }
    }
  }

  // MARK: - Connected

  private var profileFilesSection: some View {
    Section {
      ForEach(store.syncProfiles) { profile in
        NavigationLink(value: profile.id) {
          HStack(spacing: 8) {
            AgentProfileIconImage(source: profile.iconSource, pointSize: 16)
              .frame(width: 16, height: 16)
            Text(verbatim: profile.name)
            Spacer()
            Text(AgentRuntimeAdapterRegistry.displayName(for: profile.runtime))
              .foregroundStyle(.secondary)
          }
        }
        .help("View instructions, skills and links for this profile")
      }
    } header: {
      Text("Dedicated Home Files")
    } footer: {
      Text("Choose which instructions and skills to share across Macs. Sign-ins and sessions stay on this Mac.")
    }
  }

  private func profileDetail(_ profile: AgentProfile) -> some View {
    let files = store.profileFiles.filter { $0.profileID == profile.id }
    let inactive = files.filter { !$0.isActive }
    return Form {
      if let failure = store.failure ?? store.loadFailure { failureSection(failure) }
      if store.hasUnfinishedGitWork { unfinishedGitWorkSection }
      Section {
        ForEach(files.filter(\.isActive)) { file in
          profileFileRow(file)
        }
      } header: {
        Text(AgentRuntimeAdapterRegistry.displayName(for: profile.runtime))
      } footer: {
        Text("Linked files use the copy in the sync folder. Changes are sent on the next sync.")
      }

      if !inactive.isEmpty {
        Section {
          ForEach(inactive) { file in profileFileRow(file) }
        } header: {
          Text("Other Runtime")
        } footer: {
          Text("Prowl keeps this file in sync. It creates a new link only when the profile uses that runtime.")
        }
      }
    }
    .formStyle(.grouped)
    .navigationTitle(profile.name)
    .onChange(of: controlActiveState, initial: true) { _, state in
      // A macOS scene stays active while its window is visible. Check again when the user returns from
      // Finder, a terminal or the main window, where the files may have changed.
      if state == .key { store.send(.inspectProfileFiles) }
    }
  }

  private func profileFileRow(_ file: SyncProfileFile) -> some View {
    LabeledContent {
      if file.isPortable {
        Button("Show in Finder") { store.send(.showInFinderTapped(file.id)) }
          .help("Show this item in the sync folder")
      } else if file.linkState == .local || file.linkState == .missing {
        Button(file.linkState == .missing ? "Create in Sync Folder…" : "Move to Sync Folder…") {
          store.send(.moveFileTapped(file))
        }
        .disabled(!store.state.canMove(file))
        .help("Sync this item and leave a link in the profile home")
      }
    } label: {
      Text(verbatim: file.filename).monospaced()
      switch file.linkState {
      case .missing: Text("Not created")
      case .local: Text("Only on this Mac")
      case .linked: Text("Linked to sync folder")
      case .unlinked: Text("In sync folder · No local link")
      case .conflict: Text("Local item blocks the link").foregroundStyle(.orange)
      case .unavailable: Text("Check the file or link in the profile home").foregroundStyle(.orange)
      }
    }
  }

  private var automaticSyncToggle: some View {
    Toggle(
      isOn: Binding(
        get: { store.isAutomaticSyncOn }, set: { store.send(.automaticSyncToggled($0)) })
    ) {
      Text("Sync automatically while Prowl is open")
      Text("When Prowl opens, after you change a setting, and when you come back to Prowl.")
    }
    .disabled(store.isBusy)
    .help("Sync without Sync Now while Prowl is open")
  }

  private func automaticPauseSection(_ pause: ConfigSyncAutoSync.Pause?) -> some View {
    Section {
      SyncHeadline(
        title: "Automatic sync is paused",
        detail: pause?.message ?? String(localized: "It waits until you finish or undo the pull."),
        systemImage: "pause.circle", isWarning: true)
      HStack(alignment: .firstTextBaseline) {
        if store.hasUnfinishedGitWork {
          Text("Finish or undo the pull first.").font(.callout).foregroundStyle(.secondary)
        }
        Spacer()
        Button("Resume Automatic Sync") { store.send(.resumeAutomaticSyncTapped) }
          .disabled(store.isBusy || store.hasUnfinishedGitWork)
          .help("Sync now, and again by itself after each change")
      }
    }
  }

  private var stateSection: some View {
    Section {
      let headline = Self.headline(store.status, operation: store.operation)
      SyncHeadline(
        title: headline.title, detail: headline.detail, systemImage: headline.systemImage,
        isWarning: headline.isWarning)
      if let changed = store.status?.changedPaths, !changed.isEmpty {
        DisclosureGroup {
          ForEach(changed, id: \.self) { path in
            Text(path).font(.callout.monospaced()).foregroundStyle(.secondary)
          }
        } label: {
          Text(changed.count == 1 ? "1 file changed on this Mac" : "\(changed.count) files changed on this Mac")
        }
      }
      ForEach(store.status?.warnings ?? [], id: \.message) { warning in
        SyncHeadline(
          title: warning.code == SyncWarning.profileFileConflict
            ? "Profile files need attention" : "Not everything is backed up",
          detail: warning.message, systemImage: "exclamationmark.triangle",
          isWarning: true)
      }
      HStack(alignment: .firstTextBaseline) {
        VStack(alignment: .leading, spacing: 2) {
          Text(store.isAutomaticSyncOn ? "Prowl also syncs by itself." : "Prowl syncs only when you ask.")
          Text("Sync Now sends this Mac's changes and brings in the changes of your other Macs.")
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        Spacer()
        if store.isBusy {
          ProgressView().controlSize(.small)
        }
        if case .syncing = store.operation {
          Button("Cancel") { store.send(.cancelTapped) }
            .help("Stop syncing. A step that already finished stays.")
        }
        Menu {
          Button("Only Bring In Changes") { store.send(.syncTapped(.pull)) }
            .help("Bring in the changes of your other Macs, and send nothing")
          Button("Only Send Changes") { store.send(.syncTapped(.push)) }
            .help("Send this Mac's changes, and bring in nothing")
        } label: {
          Text("Sync Now")
        } primaryAction: {
          store.send(.syncTapped(.sync))
        }
        .fixedSize()
        .disabled(store.isBusy || store.hasUnfinishedGitWork)
        .help("Send this Mac's changes and bring in the changes of your other Macs")
      }
    }
  }

  @ViewBuilder private var repositorySection: some View {
    if let status = store.status {
      Section("Repository") {
        LabeledContent("Address") {
          Text(status.origin ?? "—").textSelection(.enabled).foregroundStyle(.secondary)
        }
        LabeledContent("Branch") { Text(status.branch ?? "—").foregroundStyle(.secondary) }
        if let visibility = Self.visibilityText(status.remote?.visibility) {
          LabeledContent("Visibility") { Text(visibility).foregroundStyle(.secondary) }
        }
        HStack {
          Spacer()
          Button("Show Settings Folder") { store.send(.showInFinderTapped(nil)) }
            .help("Show the folder that Prowl syncs in Finder")
        }
      }
    }
  }

  private var stopSection: some View {
    Section {
      HStack(alignment: .firstTextBaseline) {
        VStack(alignment: .leading, spacing: 2) {
          Text("Stop syncing this Mac")
          Text(
            store.canDisconnect || store.isBusy
              ? "Your settings stay on this Mac and in the repository. You can connect again later."
              : "Finish or undo the Git work in the settings folder first."
          )
          .font(.callout)
          .foregroundStyle(.secondary)
        }
        Spacer()
        Button("Stop Syncing…") { store.send(.disconnectTapped) }
          .disabled(!store.canDisconnect)
          .help("Forget the connection to the repository")
      }
    }
  }

  // MARK: - Conflict

  private func conflictSection(_ conflict: SyncConflictDetails) -> some View {
    Section {
      SyncHeadline(
        title: "Some settings changed on two Macs",
        detail: String(
          localized: """
            Choose what to keep in each of these files, or let a coding agent do it, then finish.
            """),
        systemImage: "exclamationmark.triangle", isWarning: true)
      ForEach(conflict.paths, id: \.path) { path in
        HStack(alignment: .firstTextBaseline) {
          VStack(alignment: .leading, spacing: 2) {
            Text(path.path).font(.body.monospaced())
            Text(Self.kindText(path.kind)).font(.callout).foregroundStyle(.secondary)
          }
          Spacer()
          Button("Show in Finder") { store.send(.showInFinderTapped(path.path)) }
            .help("Show this file in Finder")
        }
      }
      VStack(alignment: .leading, spacing: 4) {
        Text("To finish:")
        Group {
          Text("1. Edit each file: keep what you want, and remove any conflict markers.")
          Text("2. Mark it as resolved with git add (an agent does this when it follows the prompt).")
          Text(
            store.continueAction == .sync
              ? "3. Choose Finish Sync. Prowl completes the merge and sends it."
              : "3. Choose Finish Pull. Prowl completes the merge on this Mac only.")
        }
        .font(.callout)
        .foregroundStyle(.secondary)
      }
      HStack {
        Button("Copy Prompt for an Agent") { store.send(.copyPromptTapped) }
          .help("Copy instructions that a coding agent can follow to resolve these files")
        Spacer()
        if let progress = Self.progressText(store.operation) {
          ProgressView().controlSize(.small)
          Text(progress).foregroundStyle(.secondary)
        }
        if case .syncing = store.operation {
          Button("Cancel") { store.send(.cancelTapped) }
            .help("Stop finishing. A step that already finished stays.")
        }
        Button("Undo the Pull") { store.send(.abortTapped) }
          .disabled(store.isBusy)
          .help("Go back to how this Mac was before the pull (git merge --abort)")
        Button(store.continueAction == .sync ? "Finish Sync" : "Finish Pull") {
          store.send(.syncTapped(store.continueAction))
        }
        .disabled(store.isBusy)
        .help("Complete the merge after you resolved every file")
      }
    }
  }

  // MARK: - Failure

  private func loadFailureSection(_ failure: ConfigSyncFailure) -> some View {
    Section {
      SyncHeadline(
        title: "Prowl can't read the sync state", detail: failure.message, systemImage: "exclamationmark.triangle",
        isWarning: true)
      HStack {
        Spacer()
        Button("Try Again") { store.send(.refresh) }
          .disabled(store.isBusy)
          .help("Read the sync state again")
      }
    }
  }

  private var unfinishedGitWorkSection: some View {
    Section {
      SyncHeadline(
        title: "Git work is not finished in the settings folder",
        detail: Self.gitWorkAdvice(store.status?.gitOperation),
        systemImage: "exclamationmark.triangle", isWarning: true)
      HStack {
        Spacer()
        Button("Show Settings Folder") { store.send(.showInFinderTapped(nil)) }
          .help("Show the folder that Prowl syncs in Finder")
        Button("Check Again") { store.send(.refresh) }
          .disabled(store.isBusy)
          .help("Read the state of the settings folder again")
      }
    }
  }

  static func gitWorkAdvice(_ operation: String?) -> String {
    let name = gitOperationName(operation)
    guard let abort = gitAbortCommand(operation) else {
      return String(
        localized: """
          Some files have a conflict. Run git status in the folder, resolve or keep each file with Git, \
          then check again.
          """)
    }
    return String(
      localized: "A \(name) is in progress there. Finish it with Git, or undo it with \(abort), then check again.")
  }

  static func gitOperationName(_ operation: String?) -> String {
    switch operation {
    case "rebase": String(localized: "rebase")
    case "cherry_pick": String(localized: "cherry-pick")
    case "revert": String(localized: "revert")
    case "bisect": String(localized: "bisect")
    case "merge": String(localized: "merge")
    default: String(localized: "conflict")
    }
  }

  /// A conflict without a known operation (for example from `git stash pop`) has no safe undo: a
  /// reset can drop other staged changes, so the user looks with `git status` instead.
  static func gitAbortCommand(_ operation: String?) -> String? {
    switch operation {
    case "rebase": "git rebase --abort"
    case "cherry_pick": "git cherry-pick --abort"
    case "revert": "git revert --abort"
    case "bisect": "git bisect reset"
    case "merge": "git merge --abort"
    default: nil
    }
  }

  private func failureSection(_ failure: ConfigSyncFailure) -> some View {
    Section {
      SyncHeadline(
        title: Self.failureTitle(failure.code), detail: failure.message, systemImage: "exclamationmark.triangle",
        isWarning: true)
    }
  }

  // MARK: - Text

  struct Headline: Equatable {
    let title: LocalizedStringKey
    let detail: String
    let systemImage: String
    var isWarning = false
  }

  static func progressText(_ operation: SyncSettingsFeature.Operation?) -> String? {
    switch operation {
    case .connecting?: String(localized: "Connecting…")
    case .syncing?: String(localized: "Syncing…")
    case .movingFile?: String(localized: "Moving profile files…")
    case .checking?: String(localized: "Checking…")
    case .aborting?: String(localized: "Undoing the pull…")
    case .disconnecting?: String(localized: "Stopping…")
    case nil: nil
    }
  }

  static func headline(_ status: SyncStatusPayload?, operation: SyncSettingsFeature.Operation?) -> Headline {
    // Only a sync that finished counts as "last synced"; a failed run says so.
    let lastSync = status?.lastRun.flatMap { run -> String? in
      // Undo the Pull is a run too, but it is not a sync.
      guard run.action != "abort" else { return nil }
      let date = run.finishedAt.formatted(date: .abbreviated, time: .shortened)
      return run.result == "ok"
        ? String(localized: "Last synced \(date).") : String(localized: "The last sync did not finish (\(date)).")
    }
    if case .syncing = operation {
      return Headline(title: "Syncing…", detail: "", systemImage: "arrow.triangle.2.circlepath")
    }
    guard let status, let remote = status.remote else {
      return Headline(title: "Checking the repository…", detail: "", systemImage: "arrow.triangle.2.circlepath")
    }
    switch remote.state {
    case .unreachable:
      return Headline(
        title: "Can't reach the repository",
        detail: String(
          localized: "Check the network and your Git sign-in. Your settings on this Mac are not affected."),
        systemImage: "wifi.exclamationmark", isWarning: true)
    case .noOrigin:
      return Headline(
        title: "The repository address is missing",
        detail: String(localized: "Stop syncing, then connect again."), systemImage: "exclamationmark.triangle",
        isWarning: true)
    case .reachable:
      break
    }
    // A branch that was never pushed has no first push to do while the folder has no commit
    // (`ahead` is 0 then); only a branch that Prowl saw is gone.
    if remote.branchExists == false, status.pending == nil, remote.ahead == nil {
      return Headline(
        title: "The branch is gone from the repository",
        detail: String(localized: "Prowl does not create it again. Stop syncing, then connect again to start over."),
        systemImage: "exclamationmark.triangle", isWarning: true)
    }
    switch status.pending {
    case .firstPush:
      return Headline(
        title: "Not backed up yet",
        detail: String(localized: "Sync Now sends this Mac's settings to the repository for the first time."),
        systemImage: "icloud.and.arrow.up")
    case .firstMerge:
      return Headline(
        title: "Ready to combine the settings",
        detail: String(localized: "Sync Now merges this Mac's settings with the ones in the repository."),
        systemImage: "arrow.triangle.merge")
    case nil:
      break
    }
    let toSend = !status.changedPaths.isEmpty || (remote.ahead ?? 0) > 0
    let toReceive = (remote.behind ?? 0) > 0
    switch (toSend, toReceive) {
    case (true, true):
      return Headline(
        title: "Changes here and on your other Macs",
        detail: String(localized: "Sync Now sends this Mac's changes and brings in the others."),
        systemImage: "arrow.up.arrow.down.circle")
    case (true, false):
      return Headline(
        title: "This Mac has changes to send",
        detail: lastSync ?? String(localized: "Sync Now sends them to the repository."),
        systemImage: "arrow.up.circle")
    case (false, true):
      return Headline(
        title: "Your other Macs have new changes",
        detail: String(localized: "Sync Now brings them to this Mac."), systemImage: "arrow.down.circle")
    case (false, false):
      return Headline(
        title: "Up to date",
        detail: lastSync ?? String(localized: "This Mac and the repository have the same settings."),
        systemImage: "checkmark.circle")
    }
  }

  static func kindText(_ kind: SyncConflictPath.Kind) -> String {
    switch kind {
    case .bothModified: String(localized: "Changed on this Mac and on another Mac")
    case .bothAdded: String(localized: "Added on this Mac and on another Mac")
    case .deletedByUs: String(localized: "Deleted on this Mac, changed on another Mac")
    case .deletedByThem: String(localized: "Changed on this Mac, deleted on another Mac")
    case .addedByUs, .addedByThem, .other: String(localized: "Different on the two Macs")
    case .markersStaged: String(localized: "Marked as resolved, but it still has conflict markers")
    }
  }

  static func visibilityText(_ visibility: SyncRemoteVisibility?) -> String? {
    switch visibility {
    case .private?: String(localized: "Private")
    case .internal?: String(localized: "Internal to your organization")
    case .public?: String(localized: "Public")
    case .unknown?: String(localized: "Not known: make sure that the repository is private")
    case nil: nil
    }
  }

  private static let failureTitles: [String: LocalizedStringKey] = [
    ConfigSyncErrorCode.remoteUnreachable: "Can't reach the repository",
    ConfigSyncErrorCode.timedOut: "The repository did not answer in time",
    ConfigSyncErrorCode.remotePublic: "This repository is public",
    ConfigSyncErrorCode.identityMissing: "Git doesn't know your name yet",
    ConfigSyncErrorCode.gitNotFound: "Git is not installed",
    ConfigSyncErrorCode.ghNotFound: "The GitHub CLI could not help",
    ConfigSyncErrorCode.ghFailed: "The GitHub CLI could not help",
    ConfigSyncErrorCode.findingsBlockCommit: "This looks like a password or a token",
    ConfigSyncErrorCode.behindRemote: "Your other Macs have newer changes",
    ConfigSyncErrorCode.pushRejected: "Your other Macs have newer changes",
    ConfigSyncErrorCode.busy: "Another sync is running",
    ConfigSyncErrorCode.originMismatch: "This folder already uses another repository",
    ConfigSyncErrorCode.configInOtherRepository: "Prowl can't sync this settings folder",
    ConfigSyncErrorCode.configNotDedicated: "Prowl can't sync this settings folder",
    ConfigSyncErrorCode.ignoredFileInTheWay: "A local file is in the way",
    ConfigSyncErrorCode.remoteBranchMissing: "The branch is gone from the repository",
    ConfigSyncErrorCode.resolutionNotStaged: "A resolved file is not marked as resolved",
    ConfigSyncErrorCode.changedDuringRun: "Files changed while Prowl checked them",
  ]

  static func failureTitle(_ code: String) -> LocalizedStringKey {
    failureTitles[code] ?? "The sync did not finish"
  }
}

/// The alert and the findings sheet of the page on top. A modifier on the `NavigationStack`
/// belongs to its root page, and macOS holds a presentation of a covered page until the user goes back.
private struct SyncPresentations: ViewModifier {
  @Bindable var store: StoreOf<SyncSettingsFeature>
  let isVisible: Bool

  func body(content: Content) -> some View {
    content
      .alert(isVisible ? $store.scope(state: \.alert, action: \.alert) : .constant(nil))
      .sheet(item: isVisible ? findingsBinding : .constant(nil)) { prompt in
        SyncFindingsSheet(
          prompt: prompt, isBusy: store.isBusy,
          pushAnyway: { store.send(.pushAnywayTapped) },
          cancel: { store.send(.findingsDismissed) })
      }
  }

  private var findingsBinding: Binding<SyncSettingsFeature.FindingsPrompt?> {
    Binding(get: { store.findingsPrompt }, set: { if $0 == nil { store.send(.findingsDismissed) } })
  }
}

/// A title with an icon and secondary detail text under it.
private struct SyncHeadline: View {
  let title: LocalizedStringKey
  let detail: String
  let systemImage: String
  /// Something is wrong and needs the user: the icon is yellow, not the accent color.
  var isWarning = false

  var body: some View {
    Label {
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(.headline)
        if !detail.isEmpty {
          Text(detail)
            .font(.callout)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
        }
      }
    } icon: {
      Image(systemName: systemImage)
        .foregroundStyle(isWarning ? AnyShapeStyle(.yellow) : AnyShapeStyle(.tint))
        .accessibilityHidden(true)
    }
  }
}

extension SyncSettingsFeature.FindingsPrompt: Identifiable {
  var id: String { details.advice }
}

/// The values that stopped a push, with their masked previews.
private struct SyncFindingsSheet: View {
  let prompt: SyncSettingsFeature.FindingsPrompt
  /// The status read after the stop still runs: Send Anyway waits for it.
  let isBusy: Bool
  let pushAnyway: () -> Void
  let cancel: () -> Void

  /// The kind, the commit and the masked value: two findings in one file stay apart.
  static func findingText(_ finding: SyncFinding) -> String {
    let kind = finding.kind.displayName
    let commit = finding.commit.map { " · \(String($0.prefix(7)))" } ?? ""
    return "\(kind)\(commit) · \(finding.preview)"
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      SyncHeadline(
        title: "This looks like a secret",
        detail: String(
          localized: """
            Prowl stopped before it sent these values to the repository. Send them only if you are sure \
            that they are not passwords, tokens or keys.
            """),
        systemImage: "key", isWarning: true)
      List(Array(prompt.details.findings.enumerated()), id: \.offset) { _, finding in
        VStack(alignment: .leading, spacing: 2) {
          Text("\(finding.path)\(finding.line.map { ":\($0)" } ?? "")").font(.body.monospaced())
          Text(Self.findingText(finding)).font(.callout).foregroundStyle(.secondary)
        }
      }
      .frame(minHeight: 120)
      VStack(alignment: .leading, spacing: 2) {
        Text("To remove a value")
        Text(prompt.details.advice).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
      }
      HStack {
        if isBusy { ProgressView().controlSize(.small) }
        Spacer()
        Button("Don't Send", action: cancel)
          .keyboardShortcut(.cancelAction)
          .help("Keep the values on this Mac")
        Button("Send Anyway", action: pushAnyway)
          .disabled(isBusy)
          .help("Send these values after you checked that they are not secrets")
      }
    }
    .padding()
    .frame(minWidth: 480)
  }
}

extension SyncFinding.Kind {
  /// The name of each kind. A table, not a switch: a switch over every kind is over the complexity
  /// limit. `SyncFindingKindNameTests` checks that each kind has a name.
  static let displayNames: [SyncFinding.Kind: String] = [
    .githubToken: String(localized: "GitHub token"),
    .openAIKey: String(localized: "OpenAI key"),
    .anthropicKey: String(localized: "Anthropic key"),
    .slackToken: String(localized: "Slack token"),
    .awsKey: String(localized: "AWS key"),
    .googleKey: String(localized: "Google API key"),
    .xAIKey: String(localized: "xAI key"),
    .gitLabToken: String(localized: "GitLab token"),
    .huggingFaceToken: String(localized: "Hugging Face token"),
    .groqKey: String(localized: "Groq key"),
    .npmToken: String(localized: "npm token"),
    .stripeKey: String(localized: "Stripe key"),
    .jwt: String(localized: "JSON Web Token"),
    .urlCredentials: String(localized: "Password in a URL"),
    .privateKey: String(localized: "Private key"),
    .homePath: String(localized: "Path of this Mac"),
  ]

  var displayName: String { Self.displayNames[self] ?? rawValue }
}
