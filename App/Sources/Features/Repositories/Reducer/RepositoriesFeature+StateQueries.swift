import ComposableArchitecture
import Foundation
import IdentifiedCollections
import ProwlCLIShared

extension RepositoriesFeature.State {
  var selectedWorktreeID: Worktree.ID? {
    selection?.worktreeID
  }

  var canNavigateWorktreeHistoryBackward: Bool {
    guard canUseWorktreeHistory else { return false }
    return canNavigateWorktreeHistory(stack: worktreeHistoryBackStack)
  }

  var canNavigateWorktreeHistoryForward: Bool {
    guard canUseWorktreeHistory else { return false }
    return canNavigateWorktreeHistory(stack: worktreeHistoryForwardStack)
  }

  var selectedRepositoryID: Repository.ID? {
    guard case .repository(let repositoryID) = selection else { return nil }
    return repositoryID
  }

  var selectedRepository: Repository? {
    guard let selectedRepositoryID else { return nil }
    return repositories[id: selectedRepositoryID]
  }

  var selectedTerminalWorktree: Worktree? {
    if let selectedWorktreeID {
      return worktree(for: selectedWorktreeID)
    }
    return selectedRepository?.terminalWorktree
  }

  /// The single answer to "which worktree does a worktree-scoped action
  /// target right now": the selected terminal worktree in Normal mode, else
  /// the explicitly supplied target (the focused Canvas card, the palette's
  /// action-target ID) resolved through the full terminal-target path,
  /// including synthesized plain-folder worktrees. Entry points that generate
  /// UI for an action and the action's own execution MUST both resolve
  /// through here — three review findings came from hand-rolled halves of
  /// this logic drifting apart (docs-ai 053).
  func actionTargetTerminalWorktree(explicitTargetID: Worktree.ID?) -> Worktree? {
    selectedTerminalWorktree ?? explicitTargetID.flatMap { terminalWorktree(for: $0) }
  }

  /// Resolves a terminal target ID to its runnable worktree: a real worktree,
  /// or the synthesized worktree representing a runnable plain-folder
  /// repository (whose repository ID doubles as its terminal target ID).
  func terminalWorktree(for id: Worktree.ID) -> Worktree? {
    worktree(for: id) ?? repositories[id: id]?.terminalWorktree
  }

  /// The action that shows the terminal with this ID. A plain folder, a workspace and the folder of the coordinators
  /// have no worktree row: their target is the repository.
  func showTerminalAction(_ id: Worktree.ID, focusTerminal: Bool = false) -> RepositoriesFeature.Action {
    worktree(for: id) == nil && repositories[id: id] != nil
      ? .selectRepository(id) : .selectWorktree(id, focusTerminal: focusTerminal)
  }

  /// A Mission has the path of its worktree without a slash at the end.
  func terminalWorktree(ofMission mission: MissionRow) -> Worktree? {
    let worktrees = repositories.flatMap { Array($0.worktrees) + [$0.terminalWorktree].compactMap(\.self) }
    return worktrees.first { PathPolicy.trimmingTrailingSlashes($0.id) == mission.worktreeID }
  }

  /// The detail shows the list of the selected worktrees, and no terminal.
  var isShowingMultiSelection: Bool {
    !isShowingArchivedWorktrees && !isShowingCanvas
      && sidebarSelectedWorktreeIDs.count(where: { selectedRow(for: $0) != nil }) > 1
  }

  /// The bell is in the toolbar of a terminal and of the canvas.
  var showsNotificationsBell: Bool {
    if isShowingCanvas { return true }
    guard !isShowingMultiSelection, let selectedTerminalWorktree else { return false }
    return canShowTerminal(of: selectedTerminalWorktree.id)
  }

  /// False while the detail shows the progress of the worktree.
  func canShowTerminal(of id: Worktree.ID) -> Bool {
    guard terminalWorktree(for: id) != nil else { return false }
    guard let row = selectedRow(for: id) else { return true }
    return !row.isDeleting && !row.isArchiving && !row.isPending
  }

  var terminalStateIDs: Set<Worktree.ID> {
    Set(
      repositories.flatMap { repository -> [Worktree.ID] in
        repository.terminalWorktree.map { [$0.id] } ?? repository.worktrees.map(\.id)
      }
    )
  }

  var expandedRepositoryIDs: Set<Repository.ID> {
    let repositoryIDs = Set(repositories.map(\.id))
    let collapsedSet = Set(collapsedRepositoryIDs).intersection(repositoryIDs)
    let pendingRepositoryIDs = Set(pendingWorktrees.map(\.repositoryID))
    return repositoryIDs.subtracting(collapsedSet).union(pendingRepositoryIDs)
  }

  func worktreeID(byOffset offset: Int) -> Worktree.ID? {
    let rows = navigableWorktreeRows(includingRepositoryIDs: visibleExpandedRepositoryIDs)
    guard !rows.isEmpty else { return nil }
    if let currentID = selectedWorktreeID,
      let currentIndex = rows.firstIndex(where: { $0.id == currentID })
    {
      return rows[(currentIndex + offset + rows.count) % rows.count].id
    }
    return rows[offset > 0 ? 0 : rows.count - 1].id
  }

  var isShowingArchivedWorktrees: Bool {
    selection == .archivedWorktrees
  }

  var isShowingCanvas: Bool {
    selection == .canvas
  }

  var isShowingShelf: Bool {
    // Shelf needs at least one repository to render. Guarding here (not just
    // on entry) also covers the launch race where the repository snapshot
    // briefly repopulates books and flips `isShelfActive` on before the empty
    // entries file reconciles repos back to zero — without this a zero-repo
    // launch with "Default View = Shelf" would stick on an empty Shelf instead
    // of falling back to Normal.
    isShelfActive && !listedRepositories.isEmpty
  }

  var topSegment: TopSegment {
    if isShowingCanvas { return .canvas }
    if isShowingShelf { return .shelf }
    return .tabbed
  }

  private var canUseWorktreeHistory: Bool {
    // History navigation only makes sense when a worktree is the current
    // anchor. With selection on `.repository`, `.archivedWorktrees`, or `nil`,
    // there is no "current" position to step away from, so the menu items
    // (and their shortcuts) must be disabled.
    !isShowingShelf && !isShowingCanvas && selectedWorktreeID != nil
  }

  var archivedWorktreeIDSet: Set<Worktree.ID> {
    Set(archivedWorktrees.map(\.id))
  }

  func isWorktreeArchived(_ id: Worktree.ID) -> Bool {
    archivedWorktreeIDSet.contains(id)
  }

  private func canNavigateWorktreeHistory(stack: [Worktree.ID]) -> Bool {
    stack.reversed().contains { id in
      id != selectedWorktreeID && isSelectionValid(id, state: self)
    }
  }

  func worktreeInfo(for worktreeID: Worktree.ID) -> WorktreeInfoEntry? {
    worktreeInfoByID[worktreeID]
  }

  // The rate limit that keeps the worktree's pull request status from refreshing, if any.
  func githubRateLimitStatus(forWorktreeID worktreeID: Worktree.ID?) -> GithubRateLimitStatus? {
    guard let worktreeID, let repositoryID = repositoryID(containing: worktreeID) else {
      return nil
    }
    return GithubRateLimitStatus(
      blocks: githubRateLimitBlocks,
      hosts: githubHostsByRepositoryID[repositoryID] ?? []
    )
  }

  func codeHost(for repositoryID: Repository.ID) -> CodeHost {
    codeHostByRepositoryID[repositoryID] ?? .unknown
  }

  func codeHost(forWorktreeID worktreeID: Worktree.ID?) -> CodeHost {
    guard let worktreeID, let repositoryID = repositoryID(containing: worktreeID) else {
      return .unknown
    }
    return codeHost(for: repositoryID)
  }

  func worktreesForInfoWatcher() -> [Worktree] {
    let worktrees = repositories.flatMap(\.worktrees)
    guard !isShowingArchivedWorktrees else {
      return worktrees
    }
    let archivedSet = archivedWorktreeIDSet
    return worktrees.filter { !archivedSet.contains($0.id) }
  }

  /// Roots of plain (non-workspace) folders that should be watched for `.git`
  /// initialization. When `git init` creates a `.git` directory inside one of
  /// these folders, the watcher emits an event so the reducer can upgrade the
  /// entry from `.plain` to `.git` and discover its worktrees.
  func plainRepositoryRootsForInfoWatcher() -> [URL] {
    repositories
      .filter { $0.kind == .plain && !$0.isWorkspace && !$0.isCoordinatorFolder }
      .compactMap { $0.location.localURL }
  }

  /// Child repositories materialized inside every workspace, resolved to their
  /// on-disk working directory. Used both to refresh their live status and to
  /// render their sidebar rows. Child id is the working-directory path string.
  func resolvedWorkspaceChildren(in repository: Repository) -> [ResolvedWorkspaceChild] {
    // Workspaces are local folders (docs-ai 084 A4a).
    guard let workspace = repository.workspace, let rootURL = repository.localURL else {
      return []
    }
    return workspace.repositories.map { entry in
      let url = entry.resolvedURL(relativeTo: rootURL)
      return ResolvedWorkspaceChild(
        id: url.path(percentEncoded: false),
        workspaceID: repository.id,
        repositoryName: entry.name,
        metadataBranch: entry.branchName,
        workingDirectory: url,
        repositoryRootURL: entry.localSourceURL ?? url
      )
    }
  }

  func allResolvedWorkspaceChildren() -> [ResolvedWorkspaceChild] {
    repositories.filter(\.isWorkspace).flatMap { resolvedWorkspaceChildren(in: $0) }
  }

  /// Sidebar display rows for one workspace's children, merging the resolved
  /// metadata with live branch (`workspaceChildBranchByID`) and diff/PR info
  /// (`workspaceChildInfoByID`). Live branch falls back to the metadata branch.
  func workspaceChildRows(in repository: Repository) -> [WorkspaceChildRowModel] {
    resolvedWorkspaceChildren(in: repository).map { child in
      WorkspaceChildRowModel(
        id: child.id,
        repositoryName: child.repositoryName,
        branchName: workspaceChildBranchByID[child.id] ?? child.metadataBranch,
        info: workspaceChildInfoByID[child.id],
        workingDirectory: child.workingDirectory
      )
    }
  }

  /// Resolves a diff entry-point reference to a concrete request. Worktrees
  /// diff their own directory and host Hunk themselves; workspace children
  /// diff the child repository while hosting Hunk in their own workspace's
  /// terminal with the child directory as cwd. Child branch falls back live
  /// branch → metadata branch → repository name.
  func diffTarget(for id: DiffTargetID) -> DiffTarget? {
    switch id {
    case .worktree(let worktreeID):
      guard let worktree = worktree(for: worktreeID), worktree.availability(of: .diff).isAvailable else {
        return nil
      }
      return DiffTarget(worktree: worktree)
    case .workspaceChild(let workspaceID, let path):
      guard let workspaceRepository = repositories[id: workspaceID],
        let terminalHost = workspaceRepository.terminalWorktree,
        let child = resolvedWorkspaceChildren(in: workspaceRepository).first(where: { $0.id == path })
      else {
        return nil
      }
      // The metadata-derived root is a synchronous approximation; the diff
      // effects canonicalize it through `gitClient.repoRoot` when the action
      // runs (`AppFeature.canonicalizedDiffTarget`).
      return DiffTarget(
        id: id,
        workingDirectory: child.workingDirectory,
        branchName: workspaceChildBranchByID[child.id] ?? child.metadataBranch ?? child.repositoryName,
        repositoryRootURL: child.repositoryRootURL,
        terminalHost: terminalHost,
        terminalWorkingDirectory: child.workingDirectory
      )
    }
  }

  /// The diff target that ⌘⇧Y, the View menu, and the Command Palette act on:
  /// the selected worktree, else the selected workspace child.
  var selectedDiffTargetID: DiffTargetID? {
    if let selectedWorktreeID {
      guard worktree(for: selectedWorktreeID)?.availability(of: .diff).isAvailable != false else {
        return nil
      }
      return .worktree(selectedWorktreeID)
    }
    if let selectedWorkspaceChildID,
      let repository = selectedRepository, repository.isWorkspace
    {
      return .workspaceChild(workspaceID: repository.id, path: selectedWorkspaceChildID)
    }
    return nil
  }

  /// The cached pull request for a diff target. Worktrees read the worktree
  /// info cache; workspace children read the per-child cache, which is keyed
  /// by child path. The app wires the outgoing-changes resolver through this
  /// so an open diff window observes pull request changes.
  func pullRequest(for targetID: DiffTargetID) -> GithubPullRequest? {
    switch targetID {
    case .worktree(let worktreeID):
      return worktreeInfo(for: worktreeID)?.pullRequest
    case .workspaceChild(_, let path):
      return workspaceChildInfoByID[path]?.pullRequest
    }
  }

  struct ArchivedWorktreeGroup: Equatable {
    var repository: Repository
    var worktrees: [Worktree]
  }

  func archivedWorktreesByRepository() -> [ArchivedWorktreeGroup] {
    let archivedSet = archivedWorktreeIDSet
    var groups: [ArchivedWorktreeGroup] = []
    for repository in repositories {
      let worktrees = Array(repository.worktrees.filter { archivedSet.contains($0.id) })
      if !worktrees.isEmpty {
        groups.append(ArchivedWorktreeGroup(repository: repository, worktrees: worktrees))
      }
    }
    return groups
  }

  struct ExpiredArchivedWorktree: Equatable {
    var worktree: Worktree
    var repository: Repository
  }

  /// Archived worktrees an auto-delete pass with `period` would remove at `now`. Settings uses
  /// this to warn before a new period applies, so it must stay in sync with the deletion pass.
  func expiredArchivedWorktrees(for period: AutoDeletePeriod, now: Date) -> [ExpiredArchivedWorktree] {
    let cutoff = now.addingTimeInterval(-Double(period.rawValue) * secondsPerDay)
    return archivedWorktrees.compactMap { entry in
      guard
        entry.archivedAt <= cutoff,
        let (worktree, repository) = findWorktreeAndRepository(worktreeID: entry.id, state: self),
        !isMainWorktree(worktree),
        !deletingWorktreeIDs.contains(entry.id)
      else {
        return nil
      }
      return ExpiredArchivedWorktree(worktree: worktree, repository: repository)
    }
  }

  var canCreateWorktree: Bool {
    if repositories.isEmpty {
      return false
    }
    if let repository = repositoryForWorktreeCreation(self) {
      return !removingRepositoryIDs.contains(repository.id)
    }
    return false
  }

  func worktree(for id: Worktree.ID?) -> Worktree? {
    guard let id else { return nil }
    for repository in repositories {
      if let worktree = repository.worktrees[id: id] {
        return worktree
      }
    }
    return nil
  }

  func canvasNavigationWorktree(forRepositoryID repositoryID: Repository.ID) -> Worktree? {
    guard let repository = repositories[id: repositoryID] else { return nil }
    if repository.capabilities.supportsWorktrees {
      return worktreeRows(in: repository)
        .compactMap { worktree(for: $0.id) }
        .first
    }
    return repository.terminalWorktree
  }

  func pendingWorktree(for id: Worktree.ID?) -> PendingWorktree? {
    guard let id else { return nil }
    return pendingWorktrees.first(where: { $0.id == id })
  }

  func archiveScriptProgress(for id: Worktree.ID?) -> ArchiveScriptProgress? {
    guard let id else { return nil }
    return archiveScriptProgressByWorktreeID[id]
  }

  func shouldFocusTerminal(for worktreeID: Worktree.ID) -> Bool {
    pendingTerminalFocusWorktreeIDs.contains(worktreeID)
  }

  private func makePendingWorktreeRow(_ pending: PendingWorktree) -> WorktreeRowModel {
    let isDeleting = removingRepositoryIDs.contains(pending.repositoryID)
    return WorktreeRowModel(
      id: pending.id,
      repositoryID: pending.repositoryID,
      name: pending.progress.titleText,
      detail: pending.progress.detailText,
      folderName: nil,
      info: worktreeInfo(for: pending.id),
      isPinned: false,
      isMainWorktree: false,
      isPending: true,
      isArchiving: false,
      isDeleting: isDeleting,
      isRemovable: false
    )
  }

  private func makeWorktreeRow(
    _ worktree: Worktree,
    repositoryID: Repository.ID,
    isPinned: Bool,
    isMainWorktree: Bool
  ) -> WorktreeRowModel {
    let isDeleting =
      removingRepositoryIDs.contains(repositoryID)
      || deletingWorktreeIDs.contains(worktree.id)
    let isArchiving = archivingWorktreeIDs.contains(worktree.id)
    return WorktreeRowModel(
      id: worktree.id,
      repositoryID: repositoryID,
      name: worktree.name,
      detail: worktree.detail,
      folderName: URL(filePath: worktree.location.path, directoryHint: .isDirectory).lastPathComponent,
      info: worktreeInfo(for: worktree.id),
      isPinned: isPinned,
      isMainWorktree: isMainWorktree,
      isPending: false,
      isArchiving: isArchiving,
      isDeleting: isDeleting,
      isRemovable: !isDeleting && !isArchiving
    )
  }

  func selectedRow(for id: Worktree.ID?) -> WorktreeRowModel? {
    guard let id else { return nil }
    if isWorktreeArchived(id) {
      return nil
    }
    if let pending = pendingWorktree(for: id) {
      return makePendingWorktreeRow(pending)
    }
    for repository in repositories {
      if let worktree = repository.worktrees[id: id] {
        return makeWorktreeRow(
          worktree,
          repositoryID: repository.id,
          isPinned: pinnedWorktreeIDs.contains(worktree.id),
          isMainWorktree: isMainWorktree(worktree)
        )
      }
    }
    return nil
  }

  func repositoryName(for id: Repository.ID) -> String? {
    repositories[id: id]?.name
  }

  /// The repository roots in sidebar order, standardized once each; the loaded
  /// repositories, in their own order, when no roots are known.
  func orderedRepositoryRoots() -> [RepositoryLocation] {
    let roots = repositoryRoots.map(\.standardized)
    let rootsByID = Dictionary(roots.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var ordered: [RepositoryLocation] = []
    var seen: Set<Repository.ID> = []
    for id in sidebarLayout.repositoryIDs {
      if let root = rootsByID[id], seen.insert(id).inserted {
        ordered.append(root)
      }
    }
    for root in roots where seen.insert(root.id).inserted {
      ordered.append(root)
    }
    if ordered.isEmpty {
      ordered = listedRepositories.map(\.location.standardized)
    }
    return ordered
  }

  func orderedRepositoryIDs() -> [Repository.ID] {
    orderedRepositoryRoots().map(\.id)
  }

  /// What the sidebar lists. The folder of the coordinators is not a project.
  var sidebarProjects: SidebarProjects {
    let ids = orderedRepositoryIDs()
    guard !ids.isEmpty else { return .none }
    return ids.allSatisfy { loadFailuresByID[$0] != nil } ? .allFailed : .selectable
  }

  /// For the lists of panes and of their notifications. They have the folder of the coordinators too, at the end.
  func orderedRepositoryIDsWithCoordinators() -> [Repository.ID] {
    orderedRepositoryIDs() + repositories.filter(\.isCoordinatorFolder).map(\.id)
  }

  /// The projects of the person, without the folder of the coordinators.
  var listedRepositories: [Repository] {
    repositories.filter { !$0.isCoordinatorFolder }
  }

  func repositoryID(for worktreeID: Worktree.ID?) -> Repository.ID? {
    selectedRow(for: worktreeID)?.repositoryID
  }

  func repositoryID(containing worktreeID: Worktree.ID) -> Repository.ID? {
    for repository in repositories where repository.worktrees[id: worktreeID] != nil {
      return repository.id
    }
    return nil
  }

  func isMainWorktree(_ worktree: Worktree) -> Bool {
    worktree.isMain
  }

  func isWorktreeMerged(_ worktree: Worktree) -> Bool {
    worktreeInfoByID[worktree.id]?.pullRequest?.state == "MERGED"
  }

  func orderedPinnedWorktreeIDs(in repository: Repository) -> [Worktree.ID] {
    let archivedSet = archivedWorktreeIDSet
    return pinnedWorktreeIDs.filter { id in
      if archivedSet.contains(id) {
        return false
      }
      if let worktree = repository.worktrees[id: id] {
        return !isMainWorktree(worktree)
      }
      return false
    }
  }

  func orderedPinnedWorktrees(in repository: Repository) -> [Worktree] {
    orderedPinnedWorktreeIDs(in: repository).compactMap { repository.worktrees[id: $0] }
  }

  func replacingPinnedWorktreeIDs(
    in repository: Repository,
    with reordered: [Worktree.ID]
  ) -> [Worktree.ID] {
    let repoPinnedIDs = Set(orderedPinnedWorktreeIDs(in: repository))
    var iterator = reordered.makeIterator()
    return pinnedWorktreeIDs.map { id in
      if repoPinnedIDs.contains(id) {
        return iterator.next() ?? id
      }
      return id
    }
  }

  func orderedUnpinnedWorktreeIDs(in repository: Repository) -> [Worktree.ID] {
    let mainID = repository.worktrees.first(where: { isMainWorktree($0) })?.id
    let pinnedSet = Set(pinnedWorktreeIDs)
    let archivedSet = archivedWorktreeIDSet
    let available = repository.worktrees.filter { worktree in
      worktree.id != mainID
        && !pinnedSet.contains(worktree.id)
        && !archivedSet.contains(worktree.id)
    }
    let orderedIDs = worktreeOrderByRepository[repository.id] ?? []
    let availableIDs = Set(available.map(\.id))
    let orderedIDSet = Set(orderedIDs)
    var seen: Set<Worktree.ID> = []
    var missing: [Worktree.ID] = []
    for worktree in available where !orderedIDSet.contains(worktree.id) {
      if seen.insert(worktree.id).inserted {
        missing.append(worktree.id)
      }
    }
    var ordered: [Worktree.ID] = []
    for id in orderedIDs {
      if availableIDs.contains(id),
        seen.insert(id).inserted
      {
        ordered.append(id)
      }
    }
    return missing + ordered
  }

  func orderedUnpinnedWorktrees(in repository: Repository) -> [Worktree] {
    orderedUnpinnedWorktreeIDs(in: repository).compactMap { repository.worktrees[id: $0] }
  }

  func orderedWorktrees(in repository: Repository) -> [Worktree] {
    var ordered: [Worktree] = []
    if let mainWorktree = repository.worktrees.first(where: { isMainWorktree($0) }) {
      if !isWorktreeArchived(mainWorktree.id) {
        ordered.append(mainWorktree)
      }
    }
    ordered.append(contentsOf: orderedPinnedWorktrees(in: repository))
    ordered.append(contentsOf: orderedUnpinnedWorktrees(in: repository))
    return ordered
  }

  func isWorktreePinned(_ worktree: Worktree) -> Bool {
    pinnedWorktreeIDs.contains(worktree.id)
  }

  var confirmWorktreeAlert: RepositoriesFeature.Alert? {
    guard let alert else { return nil }
    for button in alert.buttons {
      if case .confirmArchiveWorktree(let worktreeID, let repositoryID)? = button.action.action {
        return .confirmArchiveWorktree(worktreeID, repositoryID)
      }
      if case .confirmArchiveWorktrees(let targets)? = button.action.action {
        return .confirmArchiveWorktrees(targets)
      }
    }
    return nil
  }

  /// Hashable projection of `confirmWorktreeAlert`, used as a `FocusedAction`
  /// token so the confirm command republishes only when the pending alert's
  /// targets actually change rather than on every view body run.
  var confirmWorktreeActionToken: [Worktree.ID]? {
    switch confirmWorktreeAlert {
    case .confirmArchiveWorktree(let worktreeID, _):
      return [worktreeID]
    case .confirmArchiveWorktrees(let targets):
      return targets.map(\.worktreeID)
    default:
      return nil
    }
  }

  func isRemovingRepository(_ repository: Repository) -> Bool {
    removingRepositoryIDs.contains(repository.id)
  }

  func worktreeRowSections(in repository: Repository) -> WorktreeRowSections {
    worktreeRowSections(in: repository, keepingVisible: selectedWorktreeIDsKeptVisible)
  }

  /// The selected worktrees, which a collapsed list never hides: the sidebar
  /// multi-selection and the selected worktree.
  var selectedWorktreeIDsKeptVisible: Set<Worktree.ID> {
    var worktreeIDs = sidebarSelectedWorktreeIDs
    if let selectedWorktreeID {
      worktreeIDs.insert(selectedWorktreeID)
    }
    return worktreeIDs
  }

  /// Builds the repository's rows with `keptWorktreeIDs` standing in for the selection.
  /// A view passes the selected worktrees its parent resolved, so that its body reads no
  /// selection state (docs-ai 093).
  func worktreeRowSections(
    in repository: Repository,
    keepingVisible keptWorktreeIDs: Set<Worktree.ID>
  ) -> WorktreeRowSections {
    let mainWorktree = repository.worktrees.first(where: { isMainWorktree($0) })
    let pinnedWorktrees = orderedPinnedWorktrees(in: repository)
    let unpinnedWorktrees = orderedUnpinnedWorktrees(in: repository)
    let pendingEntries = pendingWorktrees.filter { $0.repositoryID == repository.id }
    let mainRow: WorktreeRowModel? =
      if let mainWorktree, !isWorktreeArchived(mainWorktree.id) {
        makeWorktreeRow(
          mainWorktree,
          repositoryID: repository.id,
          isPinned: false,
          isMainWorktree: true
        )
      } else {
        nil
      }
    let pinnedRows = pinnedWorktrees.map {
      makeWorktreeRow($0, repositoryID: repository.id, isPinned: true, isMainWorktree: false)
    }
    let pendingRows = pendingEntries.map { makePendingWorktreeRow($0) }
    let unpinnedRows = unpinnedWorktrees.map {
      makeWorktreeRow($0, repositoryID: repository.id, isPinned: false, isMainWorktree: false)
    }
    // Main, pinned, and pending rows come first and are never hidden, so only unpinned
    // rows past the leading rows can be.
    let leadingRowCount = (mainRow == nil ? 0 : 1) + pinnedRows.count + pendingRows.count
    var hideableIDs: Set<Worktree.ID> = []
    for (index, row) in unpinnedRows.enumerated()
    where leadingRowCount + index >= WorktreeRowSections.collapsedRowCount
      && isWorktreeHideable(row.id, keepingVisible: keptWorktreeIDs)
    {
      hideableIDs.insert(row.id)
    }
    return WorktreeRowSections(
      main: mainRow,
      pinned: pinnedRows,
      pending: pendingRows,
      unpinned: unpinnedRows,
      hideableIDs: hideableIDs
    )
  }

  /// Whether a collapsed list may hide this unpinned worktree when it is past the first
  /// rows. A worktree with an open tab stays. The selected worktrees (`keptWorktreeIDs`)
  /// stay too: closing the last tab of the selected worktree leaves it tabless
  /// (`ensureInitialTab` runs only when the tabs view mounts), and a row must not vanish
  /// under the cursor. Nothing is hidden while the launch layout restore is pending,
  /// because `openedWorktreeIDs` fills only as the restored tabs come back.
  func isWorktreeHideable(_ worktreeID: Worktree.ID, keepingVisible keptWorktreeIDs: Set<Worktree.ID>) -> Bool {
    if isLaunchLayoutRestorePending { return false }
    return !openedWorktreeIDs.contains(worktreeID) && !keptWorktreeIDs.contains(worktreeID)
  }

  func isShowingAllWorktrees(in repositoryID: Repository.ID) -> Bool {
    showAllWorktreesRepositoryIDs.contains(repositoryID)
  }

  /// The rows the sidebar shows for the repository, in row order.
  func visibleWorktreeRows(in repository: Repository) -> [WorktreeRowModel] {
    worktreeRowSections(in: repository).visibleRows(isShowingAll: isShowingAllWorktrees(in: repository.id))
  }

  /// Maps a move among the visible unpinned rows to offsets in the repository's full
  /// unpinned order, the list `unpinnedWorktreesMoved` reorders. Hidden rows keep their
  /// place between the visible ones. Returns nil for offsets out of range.
  func fullUnpinnedOrderMove(
    in repository: Repository,
    offsets: IndexSet,
    destination: Int
  ) -> (offsets: IndexSet, destination: Int)? {
    let visibleIDs = Set(
      worktreeRowSections(in: repository)
        .visibleUnpinned(isShowingAll: isShowingAllWorktrees(in: repository.id))
        .map(\.id)
    )
    let fullOrder = orderedUnpinnedWorktreeIDs(in: repository)
    let positions = fullOrder.indices.filter { visibleIDs.contains(fullOrder[$0]) }
    guard offsets.allSatisfy({ positions.indices.contains($0) }),
      (0...positions.count).contains(destination)
    else { return nil }
    let mappedDestination =
      destination < positions.count
      ? positions[destination]
      : (positions.last.map { $0 + 1 } ?? 0)
    return (IndexSet(offsets.map { positions[$0] }), mappedDestination)
  }

  func worktreeRows(in repository: Repository) -> [WorktreeRowModel] {
    let sections = worktreeRowSections(in: repository)
    return sections.allRows
  }

  func orderedWorktreeRows() -> [WorktreeRowModel] {
    orderedWorktreeRows(includingRepositoryIDs: Set(repositories.map(\.id)))
  }

  func navigableWorktreeRows() -> [WorktreeRowModel] {
    navigableWorktreeRows(includingRepositoryIDs: Set(repositories.map(\.id)))
  }

  /// Rows that keyboard navigation and the numbered shortcuts walk: the visible rows of
  /// each included repository, without the rows a collapsed list hides.
  func navigableWorktreeRows(includingRepositoryIDs: Set<Repository.ID>) -> [WorktreeRowModel] {
    let repositoriesByID = Dictionary(
      repositories.map { ($0.id, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    return orderedRepositoryIDs()
      .filter { includingRepositoryIDs.contains($0) }
      .compactMap { repositoriesByID[$0] }
      .flatMap { visibleWorktreeRows(in: $0) }
  }

  func orderedWorktreeRows(includingRepositoryIDs: Set<Repository.ID>) -> [WorktreeRowModel] {
    let repositoriesByID = Dictionary(
      repositories.map { ($0.id, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    return orderedRepositoryIDs()
      .filter { includingRepositoryIDs.contains($0) }
      .compactMap { repositoriesByID[$0] }
      .flatMap { worktreeRows(in: $0) }
  }
}

struct WorktreeRowSections: Equatable {
  /// A collapsed list always shows this many rows first, counting the main worktree.
  static let collapsedRowCount = 3

  let main: WorktreeRowModel?
  let pinned: [WorktreeRowModel]
  let pending: [WorktreeRowModel]
  let unpinned: [WorktreeRowModel]
  /// Unpinned rows that a collapsed list hides: past the first `collapsedRowCount` rows,
  /// with no open tab, and not selected.
  let hideableIDs: Set<Worktree.ID>

  var allRows: [WorktreeRowModel] {
    visibleRows(isShowingAll: true)
  }

  var rowCount: Int {
    (main == nil ? 0 : 1) + pinned.count + pending.count + unpinned.count
  }

  func visibleUnpinned(isShowingAll: Bool) -> [WorktreeRowModel] {
    isShowingAll ? unpinned : unpinned.filter { !hideableIDs.contains($0.id) }
  }

  /// Every row in row order, without the hidden ones unless the list shows all.
  func visibleRows(isShowingAll: Bool) -> [WorktreeRowModel] {
    var rows: [WorktreeRowModel] = []
    if let main {
      rows.append(main)
    }
    rows.append(contentsOf: pinned)
    rows.append(contentsOf: pending)
    rows.append(contentsOf: visibleUnpinned(isShowingAll: isShowingAll))
    return rows
  }

  /// The control below the rows. A collapsed list offers to show the hidden rows. A list
  /// that shows all offers to hide them again, disabled while no row can be hidden, and
  /// shows no control when it is short enough that a collapsed list hides nothing.
  func footer(isShowingAll: Bool) -> WorktreeListFooter? {
    if isShowingAll {
      guard rowCount > Self.collapsedRowCount else { return nil }
      return .showLess(isEnabled: !hideableIDs.isEmpty)
    }
    return hideableIDs.isEmpty ? nil : .showMore(count: hideableIDs.count)
  }
}

enum WorktreeListFooter: Equatable {
  case showMore(count: Int)
  case showLess(isEnabled: Bool)
}

extension RepositoriesFeature.State {
  var canEnterShelf: Bool {
    listedRepositories.contains(where: { $0.kind == .plain }) || !orderedWorktreeRows().isEmpty
  }
}

/// Identities accepted by the archived-worktree cleanup confirmation.
nonisolated struct ArchivedAutoDeleteTarget: Equatable, Hashable, Sendable {
  var worktreeID: Worktree.ID
  var repositoryID: Repository.ID
}
