import Foundation
import IdentifiedCollections
import Testing

@testable import Prowl

@MainActor
struct EmptyStatePromptTests {
  private let project = Repository(
    location: .local(URL(fileURLWithPath: "/tmp/project")), name: "Project", kind: .plain, worktrees: [])

  // MARK: - Projects in the sidebar

  @Test func noProjectsWithoutRepositories() {
    #expect(RepositoriesFeature.State().sidebarProjects == .none)
  }

  @Test func theFolderOfTheCoordinatorsIsNotAProject() {
    #expect(RepositoriesFeature.State(repositories: [.coordinatorFolder]).sidebarProjects == .none)
    #expect(RepositoriesFeature.State(repositories: [project, .coordinatorFolder]).sidebarProjects == .selectable)
  }

  @Test func withOnlyFailedProjectsThePromptAsksToRetry() {
    var state = RepositoriesFeature.State()
    state.repositoryRoots = [project.location]
    state.loadFailuresByID = [project.id: "missing"]
    let prompt = EmptyStatePrompt(projects: state.sidebarProjects, shortcutDisplay: "⌘⇧O")
    #expect(prompt.title == "No projects could be loaded")
    #expect(prompt.message == "Retry in the sidebar, or press ⌘⇧O to add another.")
  }

  @Test func oneLoadedProjectIsEnoughToSelect() {
    let failed = RepositoryLocation.local(URL(fileURLWithPath: "/tmp/failed"))
    var state = RepositoriesFeature.State(repositories: [project])
    state.repositoryRoots = [failed, project.location]
    state.loadFailuresByID = [failed.id: "missing"]
    #expect(state.sidebarProjects == .selectable)
  }

  // MARK: - Text

  @Test func withProjectsThePromptAsksToSelectOne() {
    let prompt = EmptyStatePrompt(projects: .selectable, shortcutDisplay: "⌘⇧O")
    #expect(prompt.title == "No worktree or folder selected")
    #expect(prompt.message == "Select one in the sidebar, or press ⌘⇧O to add another.")
    #expect(prompt.systemImage == "folder")
  }

  @Test func withoutProjectsThePromptAsksToAddOne() {
    let prompt = EmptyStatePrompt(projects: .none, shortcutDisplay: "⌘⇧O")
    #expect(prompt.title == "Open a repository or folder")
    #expect(prompt.message == "Press ⌘⇧O or click Add to add one. You can also drop folders here.")
    #expect(prompt.systemImage == "folder.badge.plus")
  }

  @Test func theTextFollowsACustomShortcut() {
    #expect(EmptyStatePrompt(projects: .selectable, shortcutDisplay: "⌃⌥P").message.contains("press ⌃⌥P to"))
    #expect(EmptyStatePrompt(projects: .none, shortcutDisplay: "⌃⌥P").message.contains("Press ⌃⌥P or"))
  }

  @Test func withoutAShortcutTheTextNamesTheButton() {
    #expect(
      EmptyStatePrompt(projects: .selectable, shortcutDisplay: nil).message
        == "Select one in the sidebar, or click Add to add another.")
    #expect(
      EmptyStatePrompt(projects: .allFailed, shortcutDisplay: nil).message
        == "Retry in the sidebar, or click Add to add another.")
    #expect(
      EmptyStatePrompt(projects: .none, shortcutDisplay: nil).message
        == "Click Add to add one. You can also drop folders here.")
  }
}
