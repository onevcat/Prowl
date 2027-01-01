import Foundation
import IdentifiedCollections
import Testing

@testable import Prowl

@MainActor
struct ToolbarNotificationGroupingTests {
  @Test func groupsNotificationsByRepositoryAndWorktreeInDisplayOrder() {
    let repoAPath = "/tmp/repo-a"
    let repoBPath = "/tmp/repo-b"

    let repoAMain = makeWorktree(id: repoAPath, name: "main", repoRoot: repoAPath)
    let repoAOne = makeWorktree(id: "\(repoAPath)/one", name: "one", repoRoot: repoAPath)
    let repoATwo = makeWorktree(id: "\(repoAPath)/two", name: "two", repoRoot: repoAPath)

    let repoBMain = makeWorktree(id: repoBPath, name: "main", repoRoot: repoBPath)
    let repoBOne = makeWorktree(id: "\(repoBPath)/one", name: "one", repoRoot: repoBPath)

    let repoA = makeRepository(id: repoAPath, name: "Repo A", worktrees: [repoAMain, repoAOne, repoATwo])
    let repoB = makeRepository(id: repoBPath, name: "Repo B", worktrees: [repoBMain, repoBOne])

    var state = RepositoriesFeature.State(repositories: [repoA, repoB])
    state.repositoryRoots = [repoA.location, repoB.location]
    state.sidebarLayout = SidebarLayout(repositoryIDs: [repoB.id, repoA.id])
    state.worktreeOrderByRepository[repoA.id] = [repoATwo.id, repoAOne.id]

    let manager = WorktreeTerminalManager(runtime: GhosttyRuntime())
    manager.state(for: repoAOne).notifications = [
      WorktreeTerminalNotification(surfaceId: UUID(), title: "A1", body: "done", isRead: true)
    ]
    manager.state(for: repoATwo).notifications = [
      WorktreeTerminalNotification(surfaceId: UUID(), title: "A2", body: "done")
    ]
    manager.state(for: repoBOne).notifications = [
      WorktreeTerminalNotification(surfaceId: UUID(), title: "B1", body: "done", isRead: true)
    ]

    let groups = state.toolbarNotificationGroups(terminalManager: manager)

    #expect(groups.map(\.id) == [repoB.id, repoA.id])
    #expect(groups[0].worktrees.map(\.id) == [repoBOne.id])
    #expect(groups[1].worktrees.map(\.id) == [repoATwo.id, repoAOne.id])
    #expect(groups[1].unseenWorktreeCount == 1)
  }

  @Test func omitsArchivedAndEmptyNotificationGroups() {
    let repoAPath = "/tmp/repo-a"
    let repoBPath = "/tmp/repo-b"

    let repoAMain = makeWorktree(id: repoAPath, name: "main", repoRoot: repoAPath)
    let repoAArchived = makeWorktree(id: "\(repoAPath)/archived", name: "archived", repoRoot: repoAPath)
    let repoBMain = makeWorktree(id: repoBPath, name: "main", repoRoot: repoBPath)
    let repoBEmpty = makeWorktree(id: "\(repoBPath)/empty", name: "empty", repoRoot: repoBPath)

    let repoA = makeRepository(id: repoAPath, name: "Repo A", worktrees: [repoAMain, repoAArchived])
    let repoB = makeRepository(id: repoBPath, name: "Repo B", worktrees: [repoBMain, repoBEmpty])

    var state = RepositoriesFeature.State(repositories: [repoA, repoB])
    state.repositoryRoots = [repoA.location, repoB.location]
    state.archivedWorktrees = [ArchivedWorktree(id: repoAArchived.id, archivedAt: .distantPast)]

    let manager = WorktreeTerminalManager(runtime: GhosttyRuntime())
    manager.state(for: repoAArchived).notifications = [
      WorktreeTerminalNotification(surfaceId: UUID(), title: "Archived", body: "hidden")
    ]

    let groups = state.toolbarNotificationGroups(terminalManager: manager)

    #expect(groups.isEmpty)
  }

  @Test func unseenWorktreeCountUsesUnreadNotificationsOnly() {
    let repoPath = "/tmp/repo"
    let main = makeWorktree(id: repoPath, name: "main", repoRoot: repoPath)
    let readOnly = makeWorktree(id: "\(repoPath)/read-only", name: "read-only", repoRoot: repoPath)
    let mixed = makeWorktree(id: "\(repoPath)/mixed", name: "mixed", repoRoot: repoPath)

    let repo = makeRepository(id: repoPath, name: "Repo", worktrees: [main, readOnly, mixed])
    var state = RepositoriesFeature.State(repositories: [repo])
    state.repositoryRoots = [repo.location]

    let manager = WorktreeTerminalManager(runtime: GhosttyRuntime())
    manager.state(for: readOnly).notifications = [
      WorktreeTerminalNotification(surfaceId: UUID(), title: "Read 1", body: "done", isRead: true)
    ]
    manager.state(for: mixed).notifications = [
      WorktreeTerminalNotification(surfaceId: UUID(), title: "Read 2", body: "done", isRead: true),
      WorktreeTerminalNotification(surfaceId: UUID(), title: "Unread", body: "new", isRead: false),
    ]

    let groups = state.toolbarNotificationGroups(terminalManager: manager)

    #expect(groups.count == 1)
    #expect(groups[0].notificationCount == 3)
    #expect(groups[0].unseenWorktreeCount == 1)
  }

  @Test func keepsReadOnlyNotificationsInGroups() {
    let repoPath = "/tmp/repo"
    let main = makeWorktree(id: repoPath, name: "main", repoRoot: repoPath)
    let feature = makeWorktree(id: "\(repoPath)/feature", name: "feature", repoRoot: repoPath)

    let repo = makeRepository(id: repoPath, name: "Repo", worktrees: [main, feature])
    var state = RepositoriesFeature.State(repositories: [repo])
    state.repositoryRoots = [repo.location]

    let manager = WorktreeTerminalManager(runtime: GhosttyRuntime())
    manager.state(for: feature).notifications = [
      WorktreeTerminalNotification(surfaceId: UUID(), title: "Read", body: "kept", isRead: true)
    ]

    let groups = state.toolbarNotificationGroups(terminalManager: manager)

    #expect(groups.map(\.id) == [repo.id])
    #expect(groups[0].worktrees.map(\.id) == [feature.id])
    #expect(groups[0].unseenWorktreeCount == 0)
  }

  @Test func customTitleOverridesGroupName() {
    let repoPath = "/tmp/repo"
    let main = makeWorktree(id: repoPath, name: "main", repoRoot: repoPath)
    let feature = makeWorktree(id: "\(repoPath)/feature", name: "feature", repoRoot: repoPath)
    let repo = makeRepository(id: repoPath, name: "Repo", worktrees: [main, feature])
    var state = RepositoriesFeature.State(repositories: [repo])
    state.repositoryRoots = [repo.location]

    let manager = WorktreeTerminalManager(runtime: GhosttyRuntime())
    manager.state(for: feature).notifications = [
      WorktreeTerminalNotification(surfaceId: UUID(), title: "Note", body: "done")
    ]

    let groups = state.toolbarNotificationGroups(
      terminalManager: manager,
      customTitles: [repo.id: "Aliased Repo"]
    )

    #expect(groups.count == 1)
    #expect(groups[0].name == "Aliased Repo")
  }

  @Test func missingCustomTitleFallsBackToRepositoryName() {
    let repoPath = "/tmp/repo"
    let main = makeWorktree(id: repoPath, name: "main", repoRoot: repoPath)
    let feature = makeWorktree(id: "\(repoPath)/feature", name: "feature", repoRoot: repoPath)
    let repo = makeRepository(id: repoPath, name: "Repo", worktrees: [main, feature])
    var state = RepositoriesFeature.State(repositories: [repo])
    state.repositoryRoots = [repo.location]

    let manager = WorktreeTerminalManager(runtime: GhosttyRuntime())
    manager.state(for: feature).notifications = [
      WorktreeTerminalNotification(surfaceId: UUID(), title: "Note", body: "done")
    ]

    let groups = state.toolbarNotificationGroups(terminalManager: manager, customTitles: [:])

    #expect(groups.count == 1)
    #expect(groups[0].name == "Repo")
  }

  /// A plain folder and a workspace have a terminal but no worktrees.
  @Test func foldersAndWorkspacesAreInTheListInDisplayOrder() {
    let repo = makeRepository(
      id: "/tmp/repo", name: "Repo", worktrees: [makeWorktree(id: "/tmp/repo", name: "main", repoRoot: "/tmp/repo")])
    let folder = makeFolder(id: "/tmp/folder", name: "folder")
    let workspace = makeFolder(
      id: "/tmp/workspace", name: "workspace", workspace: ProjectWorkspace(title: "workspace", repositories: []))
    let quiet = makeFolder(id: "/tmp/quiet", name: "quiet")
    var state = RepositoriesFeature.State(repositories: [repo, folder, workspace, quiet])
    state.repositoryRoots = [repo.location, folder.location, workspace.location, quiet.location]
    state.sidebarLayout = SidebarLayout(repositoryIDs: [workspace.id, repo.id, folder.id, quiet.id])

    let manager = WorktreeTerminalManager(runtime: GhosttyRuntime())
    for (repository, isRead) in [(repo, true), (folder, false), (workspace, false)] {
      let worktree = repository.terminalWorktree ?? repository.worktrees[0]
      manager.state(for: worktree).notifications = [
        WorktreeTerminalNotification(surfaceId: UUID(), title: "Note", body: "done", isRead: isRead)
      ]
    }

    let groups = state.toolbarNotificationGroups(terminalManager: manager)

    #expect(groups.map(\.id) == [workspace.id, repo.id, folder.id])
    #expect(groups.map { $0.worktrees.map(\.id) } == [[workspace.id], ["/tmp/repo"], [folder.id]])
    #expect(groups.map(\.unseenWorktreeCount) == [1, 0, 1])
  }

  @Test func theInAppSettingAppliesToAFolder() {
    let folder = makeFolder(id: "/tmp/folder", name: "folder")
    var state = RepositoriesFeature.State(repositories: [folder])
    state.repositoryRoots = [folder.location]
    let manager = WorktreeTerminalManager(runtime: GhosttyRuntime())
    manager.setNotificationsEnabled(false)
    let terminal = folder.terminalWorktree.map { manager.state(for: $0) }

    _ = terminal?.appendNotification(title: "Note", body: "done", surfaceId: UUID())
    #expect(state.toolbarNotificationGroups(terminalManager: manager).isEmpty)

    manager.setNotificationsEnabled(true)
    _ = terminal?.appendNotification(title: "Note", body: "done", surfaceId: UUID())
    #expect(state.toolbarNotificationGroups(terminalManager: manager).map(\.unseenWorktreeCount) == [1])

    manager.setNotificationsEnabled(false)
    #expect(state.toolbarNotificationGroups(terminalManager: manager).map(\.unseenWorktreeCount) == [0])
  }

  /// The name of a folder is also the name of its only place, so one line has it.
  @Test func aGroupShowsOneNameOnce() {
    func group(_ name: String, _ worktrees: [String]) -> ToolbarNotificationRepositoryGroup {
      ToolbarNotificationRepositoryGroup(
        id: name, name: name,
        worktrees: worktrees.map {
          ToolbarNotificationWorktreeGroup(id: $0, name: $0, notifications: [], hasUnseenNotifications: true)
        })
    }
    #expect(group("folder", ["folder"]).hasOneName)
    #expect(!group("My Folder", ["folder"]).hasOneName)
    #expect(!group("repo", ["repo", "feature"]).hasOneName)
  }

  private func makeWorktree(
    id: String,
    name: String,
    repoRoot: String
  ) -> Worktree {
    Worktree(
      id: id,
      name: name,
      detail: "detail",
      workingDirectory: URL(fileURLWithPath: id),
      repositoryRootURL: URL(fileURLWithPath: repoRoot)
    )
  }

  private func makeFolder(id: String, name: String, workspace: ProjectWorkspace? = nil) -> Repository {
    Repository(
      id: id, rootURL: URL(fileURLWithPath: id), name: name, kind: .plain, worktrees: [], workspace: workspace)
  }

  private func makeRepository(
    id: String,
    name: String,
    worktrees: [Worktree]
  ) -> Repository {
    Repository(
      id: id,
      rootURL: URL(fileURLWithPath: id),
      name: name,
      worktrees: IdentifiedArray(uniqueElements: worktrees)
    )
  }
}
