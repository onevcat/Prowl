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
    #expect(!RepositoriesFeature.State().hasSidebarProjects)
  }

  @Test func theFolderOfTheCoordinatorsIsNotAProject() {
    #expect(!RepositoriesFeature.State(repositories: [.coordinatorFolder]).hasSidebarProjects)
    #expect(RepositoriesFeature.State(repositories: [project, .coordinatorFolder]).hasSidebarProjects)
  }

  @Test func aProjectThatFailedToLoadCounts() {
    var state = RepositoriesFeature.State()
    state.repositoryRoots = [project.location]
    state.loadFailuresByID = [project.id: "missing"]
    #expect(state.hasSidebarProjects)
  }

  // MARK: - Text

  @Test func withProjectsThePromptAsksToSelectOne() {
    let prompt = EmptyStatePrompt(hasProjects: true, shortcutDisplay: "⌘⇧O")
    #expect(prompt.title == "No worktree or folder selected")
    #expect(prompt.message == "Select one in the sidebar, or press ⌘⇧O to add another.")
    #expect(prompt.systemImage == "folder")
  }

  @Test func withoutProjectsThePromptAsksToAddOne() {
    let prompt = EmptyStatePrompt(hasProjects: false, shortcutDisplay: "⌘⇧O")
    #expect(prompt.title == "Open a repository or folder")
    #expect(prompt.message == "Press ⌘⇧O or click Add to add one. You can also drop folders here.")
    #expect(prompt.systemImage == "folder.badge.plus")
  }

  @Test func theTextFollowsACustomShortcut() {
    #expect(EmptyStatePrompt(hasProjects: true, shortcutDisplay: "⌃⌥P").message.contains("press ⌃⌥P to"))
    #expect(EmptyStatePrompt(hasProjects: false, shortcutDisplay: "⌃⌥P").message.contains("Press ⌃⌥P or"))
  }

  @Test func withoutAShortcutTheTextNamesTheButton() {
    #expect(
      EmptyStatePrompt(hasProjects: true, shortcutDisplay: nil).message
        == "Select one in the sidebar, or click Add to add another.")
    #expect(
      EmptyStatePrompt(hasProjects: false, shortcutDisplay: nil).message
        == "Click Add to add one. You can also drop folders here.")
  }
}
