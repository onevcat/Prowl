import Foundation
import Testing

@testable import ProwlMirror_iOS

/// Add Project from the phone (docs-ai 099 D2): suggestions, browse, confirm, and the add with
/// the repeat rules of a setup write.
@MainActor
struct MirrorAddProjectTests {
  // MARK: - Suggested and Browse

  @Test func suggestionsAreTheRepositoriesNextToTheProjects() async throws {
    let mac = FakeProjectMac()
    let model = MirrorAddProjectModel(knownRoots: ["/Projects/Prowl"], channel: mac.channel)
    #expect(model.suggestions == nil)

    await model.loadSuggestions()

    guard case .loaded(let suggestions)? = model.suggestions else {
      Issue.record("Expected suggestions, got \(String(describing: model.suggestions))")
      return
    }
    #expect(suggestions.map(\.name) == ["Kingfisher"])
    #expect(suggestions.first?.parentPath == "/Projects")
  }

  @Test func aFailedReadOffersRetryAndALeftReadAsksAgainLater() async throws {
    let mac = FakeProjectMac()
    let model = MirrorAddProjectModel(knownRoots: [], channel: mac.channel)
    mac.reachable = false
    await model.loadSuggestions()
    guard case .failed? = model.suggestions else {
      Issue.record("Expected a failure, got \(String(describing: model.suggestions))")
      return
    }

    // The person left the screen while the read waited: no failure, the next visit reads.
    mac.reachable = true
    mac.cancelsReads = true
    await model.loadFolder(nil)
    #expect(model.folders[nil] == nil)
  }

  @Test func browseStartsAtHomeAndMarksEachFolder() async throws {
    let mac = FakeProjectMac()
    let model = MirrorAddProjectModel(
      knownRoots: ["/Projects/Prowl/", "/Projects/Other", "/Work/App"], channel: mac.channel)
    #expect(model.quickLinks == ["/Projects", "/Work"])

    await model.loadFolder(nil)

    guard case .loaded(let home)? = model.folders[nil] else {
      Issue.record("Expected the home folder")
      return
    }
    #expect(home.path == "/Users/me")
    #expect(home.parentPath == "/Users")
    let documents = try #require(home.entries.first { $0.name == "Documents" })
    #expect(documents.needsMac)
    #expect(!documents.isAccessible)
    guard case .foldersList(let input) = try #require(mac.sent.last?.command) else {
      Issue.record("Expected foldersList")
      return
    }
    #expect(input.path == nil)

    await model.loadFolder("/Projects")
    guard case .loaded(let projects)? = model.folders["/Projects"] else {
      Issue.record("Expected /Projects")
      return
    }
    let prowl = try #require(projects.entries.first { $0.name == "Prowl" })
    #expect(prowl.isRepository && prowl.alreadyAdded)
    let notes = try #require(projects.entries.first { $0.name == "Notes" })
    #expect(!notes.isRepository && !notes.alreadyAdded && !notes.needsMac)

    // A pasted path: `~` is the home folder of the Mac; a relative path is refused.
    #expect(model.pastedPath("  ~/Code/ ") == "/Users/me/Code")
    #expect(model.pastedPath("/Projects/Notes/") == "/Projects/Notes")
    #expect(model.pastedPath("Projects/Notes") == nil)
  }

  // MARK: - Protected folders

  /// A listing does not look inside a protected folder. Opening it makes the Mac try: a
  /// folder that macOS allows is listed, and the screen can go there.
  @Test func aProtectedFolderThatTheMacCanReadOpens() async throws {
    let mac = FakeProjectMac()
    mac.store = FakeProjectMac.store(desktop: nil)
    let model = MirrorAddProjectModel(knownRoots: [], channel: mac.channel)
    await model.loadFolder(nil)
    guard case .loaded(let home)? = model.folders[nil] else {
      Issue.record("Expected the home folder")
      return
    }
    #expect(try #require(home.entries.first { $0.name == "Desktop" }).needsMac)

    #expect(await model.open("/Users/me/Desktop") == .listed)

    #expect(model.openingPath == nil)
    guard case .loaded(let desktop)? = model.folders["/Users/me/Desktop"] else {
      Issue.record("Expected the Desktop folder")
      return
    }
    let sketches = try #require(desktop.entries.first)
    #expect(sketches.name == "Sketches" && sketches.isRepository && !sketches.needsMac)
  }

  /// macOS denies the folder, or still asks on the Mac: the folder does not open, nothing
  /// is listed for it, and the reason is ready for the alert.
  @Test(arguments: [
    ("denied", "macOS Does Not Allow This Folder"), ("no_answer", "The Mac Did Not Answer"),
  ])
  func aProtectedFolderThatTheMacCannotReadSaysWhy(reason: String, title: String) async throws {
    let mac = FakeProjectMac()
    mac.store = FakeProjectMac.store(desktop: reason)
    let model = MirrorAddProjectModel(knownRoots: [], channel: mac.channel)

    guard case .failed(let failure) = await model.open("/Users/me/Desktop") else {
      Issue.record("Expected a failure")
      return
    }
    #expect(failure.title == title)
    #expect(failure.message.contains("/Users/me/Desktop"))
    #expect(model.folders["/Users/me/Desktop"] == nil)
    #expect(model.openingPath == nil)
  }

  /// A Mac before the tries refuses every protected folder and gives no reason.
  @Test func aRefusalWithoutAReasonSaysToAddTheFolderOnTheMac() async throws {
    let refusal = MirrorJSON.object([
      "ok": .bool(false),
      "error": .object([
        "code": .string("FOLDER_NEEDS_MAC"), "message": .string("protected"),
        "details": .object(["path": .string("/Users/me/Documents")]),
      ]),
    ])
    let channel = MirrorSetupChannel(send: { _, _, _ in refusal }, reconnect: { true })
    let model = MirrorAddProjectModel(knownRoots: [], channel: channel)

    guard case .failed(let failure) = await model.open("/Users/me/Documents") else {
      Issue.record("Expected a failure")
      return
    }
    #expect(failure.title == "Add This Folder on the Mac")
  }

  @Test func aFolderThatDoesNotOpenForAnotherReasonShowsTheMessageOfTheMac() async throws {
    let mac = FakeProjectMac()
    let model = MirrorAddProjectModel(knownRoots: [], channel: mac.channel)

    #expect(
      await model.open("/Users/me/Gone")
        == .failed(.init(title: "The Folder Did Not Open", message: "No folder is at this path.")))
  }

  /// Only a pasted path that makes a project goes on to Confirm. A protected folder that the
  /// Mac cannot read, and every other failure, stays where the person typed the path.
  @Test func aPastedPathInADeniedFolderFailsBeforeConfirm() async throws {
    let mac = FakeProjectMac()
    let model = MirrorAddProjectModel(knownRoots: [], channel: mac.channel)

    guard case .failed(let failure) = await model.openPasted("/Users/me/Documents/App") else {
      Issue.record("Expected a failure")
      return
    }
    #expect(failure.title == "macOS Does Not Allow This Folder")
    #expect(model.openingPath == nil)

    #expect(await model.openPasted("/Projects/Kingfisher/Sources") == .listed)
    #expect(model.resolvedProject?.root == "/Projects/Kingfisher")
    // Any other failure stays here too, with the message of the Mac.
    #expect(
      await model.openPasted("/Projects/Gone")
        == .failed(.init(title: "The Folder Did Not Open", message: "No folder is at this path.")))
  }

  /// The person left the screen while the Mac still answered: the answer is dropped, also
  /// when it arrives, and the rows are free for the next open at once.
  @Test func anOpenThatThePersonLeftHasNoResult() async throws {
    let mac = FakeProjectMac()
    mac.holds = ["/Projects/Notes"]
    let model = MirrorAddProjectModel(knownRoots: [], channel: mac.channel)

    let left = Task { await model.openPasted("/Projects/Notes") }
    while !mac.isHolding("/Projects/Notes") { await Task.yield() }
    #expect(model.openingPath == "/Projects/Notes")
    model.abandonOpen()
    #expect(model.openingPath == nil)
    mac.release("/Projects/Notes")

    #expect(await left.value == .abandoned)
    #expect(model.openingPath == nil)
  }

  // MARK: - Confirm

  @Test func aSubfolderOfARepositoryConfirmsTheRepositoryRoot() async throws {
    let mac = FakeProjectMac()
    let model = MirrorAddProjectModel(knownRoots: ["/Projects/Prowl"], channel: mac.channel)

    await model.resolve("/Projects/Kingfisher/Sources")

    let project = try #require(model.resolvedProject)
    #expect(project.root == "/Projects/Kingfisher")
    #expect(project.isRepository)
    #expect(project.name == "Kingfisher")
    #expect(!project.alreadyAdded)
    #expect(model.parentPathIfTheNameIsTaken(project) == nil)
    #expect(model.canAdd)
  }

  @Test func aNameThatNewSessionListsShowsTheFolderOfTheProject() async throws {
    let mac = FakeProjectMac()
    let model = MirrorAddProjectModel(knownRoots: ["/Work/Kingfisher/"], channel: mac.channel)

    await model.resolve("/Projects/Kingfisher")

    let project = try #require(model.resolvedProject)
    #expect(model.parentPathIfTheNameIsTaken(project) == "/Projects")
  }

  @Test func aProtectedFolderMustBeAddedOnTheMac() async throws {
    let mac = FakeProjectMac()
    let model = MirrorAddProjectModel(knownRoots: [], channel: mac.channel)

    await model.resolve("/Users/me/Documents/App")

    #expect(model.confirmation == .needsMac(.init(path: "/Users/me/Documents", reason: .denied)))
    #expect(!model.canAdd)
    #expect(await model.add() == nil)
    #expect(!mac.sent.contains { if case .projectsAdd = $0.command { true } else { false } })
  }

  // MARK: - Add

  @Test func addSendsTheConfirmedRootAndReturnsTheWorktree() async throws {
    let mac = FakeProjectMac()
    let model = MirrorAddProjectModel(knownRoots: ["/Projects/Prowl"], channel: mac.channel)
    await model.resolve("/Projects/Kingfisher/Sources")

    let added = try #require(await model.add())

    #expect(added == .init(worktreeID: "/Projects/Kingfisher", root: "/Projects/Kingfisher", name: "Kingfisher"))
    guard case .projectsAdd(let input) = try #require(mac.sent.last?.command) else {
      Issue.record("Expected projectsAdd")
      return
    }
    #expect(input == .init(path: "/Projects/Kingfisher/Sources", expectedRoot: "/Projects/Kingfisher"))
    #expect(mac.store.projects == ["/Projects/Prowl", "/Projects/Kingfisher"])
  }

  @Test func aRootThatChangedOnTheMacIsConfirmedAgainWithANewRequest() async throws {
    let mac = FakeProjectMac()
    let model = MirrorAddProjectModel(knownRoots: ["/Projects/Prowl"], channel: mac.channel)
    await model.resolve("/Projects/Kingfisher/Sources")
    // The folder became a repository of its own after the person saw Confirm.
    mac.store = FakeProjectMac.store(sourcesIsARepository: true)

    #expect(await model.add() == nil)

    #expect(model.resolvedProject?.root == "/Projects/Kingfisher/Sources")
    #expect(model.notice != nil)
    #expect(mac.store.projects == ["/Projects/Prowl"])
    let refused = try #require(mac.sent.last { if case .projectsAdd = $0.command { true } else { false } })

    let added = try #require(await model.add())

    #expect(added.root == "/Projects/Kingfisher/Sources")
    let sent = try #require(mac.sent.last)
    #expect(sent.requestID != refused.requestID)
    guard case .projectsAdd(let input) = sent.command else {
      Issue.record("Expected projectsAdd")
      return
    }
    #expect(input.expectedRoot == "/Projects/Kingfisher/Sources")
  }

  @Test func aFolderThatIsProtectedNowSaysToAddItOnTheMac() async throws {
    let mac = FakeProjectMac()
    let model = MirrorAddProjectModel(knownRoots: [], channel: mac.channel)
    await model.resolve("/Projects/Notes")
    mac.store = FakeProjectMac.store(protects: "/Projects/Notes")

    #expect(await model.add() == nil)

    #expect(model.confirmation == .needsMac(.init(path: "/Projects/Notes", reason: .denied)))
    #expect(mac.store.projects == ["/Projects/Prowl"])
  }

  @Test func aProjectThatTheMacStoredAndCouldNotLoadIsAddedWithItsProblem() async throws {
    let mac = FakeProjectMac()
    let model = MirrorAddProjectModel(knownRoots: [], channel: mac.channel)
    await model.resolve("/Projects/Kingfisher")
    mac.addAnswer = .object([
      "ok": .bool(false), "command": .string("projects.add"),
      "error": .object([
        "code": .string("PROJECTS_FAILED"), "message": .string("The project failed to load."),
        "details": .object([
          "root": .string("/Projects/Kingfisher/"), "name": .string("Kingfisher"), "added": .bool(true),
        ]),
      ]),
    ])

    let added = try #require(await model.add())

    // The sheet closes: another add would change nothing on the Mac.
    #expect(
      added
        == .init(
          worktreeID: nil, root: "/Projects/Kingfisher/", name: "Kingfisher", problem: "The project failed to load."))
    #expect(model.error == nil)
  }

  @Test func aProjectThatTheMacCouldNotAddKeepsConfirmOpen() async throws {
    let mac = FakeProjectMac()
    let model = MirrorAddProjectModel(knownRoots: [], channel: mac.channel)
    await model.resolve("/Projects/Kingfisher")
    mac.addAnswer = .object([
      "ok": .bool(false), "command": .string("projects.add"),
      "error": .object(["code": .string("PROJECTS_FAILED"), "message": .string("The folder cannot be read.")]),
    ])

    #expect(await model.add() == nil)

    #expect(model.error == "The folder cannot be read.")
    #expect(model.canAdd)
  }

  @Test func aLostResponseOnTheSameHostRunRepeatsTheAddWithItsRequestID() async throws {
    let mac = FakeProjectMac()
    let model = MirrorAddProjectModel(knownRoots: [], channel: mac.channel)
    await model.resolve("/Projects/Kingfisher")
    mac.loseResponses = 1

    let added = try #require(await model.add())

    #expect(added.worktreeID == "/Projects/Kingfisher")
    let adds = mac.sent.filter { if case .projectsAdd = $0.command { true } else { false } }
    #expect(adds.count == 2)
    #expect(Set(adds.map(\.requestID)).count == 1)
    #expect(mac.store.projects == ["/Projects/Prowl", "/Projects/Kingfisher"])
  }

  @Test func afterAHostRestartTheAddIsDoneOnlyWhenTheMacReportsTheRoot() async throws {
    let mac = FakeProjectMac()
    let model = MirrorAddProjectModel(knownRoots: [], channel: mac.channel)
    await model.resolve("/Projects/Kingfisher/Sources")
    mac.loseResponses = 1
    mac.restartsOnReconnect = true

    let added = try #require(await model.add())

    // No second add: the Mac reported the root as a project, and `list` gave its worktree.
    #expect(added == .init(worktreeID: "/Projects/Kingfisher", root: "/Projects/Kingfisher", name: "Kingfisher"))
    #expect(mac.sent.map(\.name) == ["resolve", "add", "resolve", "list"])
  }

  /// An SSH project can have the path of the project on the Mac. After a lost response, the
  /// read-back takes only the worktree on the Mac.
  @Test func theReadBackTakesTheWorktreeOnTheMacAndNotAnSSHProjectAtTheSamePath() async throws {
    let mac = FakeProjectMac()
    mac.remoteWorktrees = [FakeProjectMac.sshWorktree(root: "/Projects/Kingfisher")]
    let model = MirrorAddProjectModel(knownRoots: [], channel: mac.channel)
    await model.resolve("/Projects/Kingfisher")
    mac.loseResponses = 1
    mac.restartsOnReconnect = true

    let added = try #require(await model.add())

    #expect(added.worktreeID == "/Projects/Kingfisher")
  }

  @Test func theReadBackFindsNoWorktreeWhenOnlyAnSSHProjectHasThePath() async throws {
    let mac = FakeProjectMac()
    mac.remoteWorktrees = [FakeProjectMac.sshWorktree(root: "/Projects/Kingfisher")]
    mac.listsTheStore = false
    let model = MirrorAddProjectModel(knownRoots: [], channel: mac.channel)
    await model.resolve("/Projects/Kingfisher")
    mac.loseResponses = 1
    mac.restartsOnReconnect = true

    let added = try #require(await model.add())

    // New Session finds the worktree by the root on its next load (MirrorLaunchModel).
    #expect(added == .init(worktreeID: nil, root: "/Projects/Kingfisher", name: "Kingfisher"))
  }

  /// The person goes back from Confirm and picks another folder. The late answer for the first
  /// folder, or its cancellation, does not change Confirm.
  @Test func aLateAnswerForAnEarlierFolderDoesNotChangeConfirm() async throws {
    for cancels in [false, true] {
      let mac = FakeProjectMac()
      let model = MirrorAddProjectModel(knownRoots: [], channel: mac.channel)
      mac.holds = ["/Projects/Notes"]
      mac.cancelsHeld = cancels
      let first = Task { await model.resolve("/Projects/Notes") }
      while !mac.isHolding("/Projects/Notes") { await Task.yield() }

      await model.resolve("/Projects/Kingfisher")
      #expect(model.resolvedProject?.root == "/Projects/Kingfisher")

      mac.release("/Projects/Notes")
      await first.value
      #expect(model.confirmedPath == "/Projects/Kingfisher")
      #expect(model.resolvedProject?.root == "/Projects/Kingfisher")
      #expect(model.canAdd)
    }
  }

  @Test func afterAHostRestartAnAddThatDidNotArriveStaysOnScreen() async throws {
    let mac = FakeProjectMac()
    let model = MirrorAddProjectModel(knownRoots: [], channel: mac.channel)
    await model.resolve("/Projects/Kingfisher")
    mac.dropRequests = 1
    mac.restartsOnReconnect = true

    #expect(await model.add() == nil)

    #expect(model.error != nil)
    #expect(model.resolvedProject?.root == "/Projects/Kingfisher")
    #expect(model.canAdd)
    #expect(mac.sent.map(\.name) == ["resolve", "add", "resolve"])
    #expect(mac.store.projects == ["/Projects/Prowl"])
  }

  @Test func aMacThatCannotBeReachedKeepsConfirmOpen() async throws {
    let mac = FakeProjectMac()
    let model = MirrorAddProjectModel(knownRoots: [], channel: mac.channel)
    await model.resolve("/Projects/Kingfisher")
    mac.reachable = false

    #expect(await model.add() == nil)

    #expect(model.error != nil)
    #expect(model.canAdd)
  }
}

extension MirrorAddProjectModel {
  fileprivate var resolvedProject: Project? {
    if case .resolved(let project)? = confirmation { return project }
    return nil
  }
}

/// A Mac with projects in memory, whose answers can be lost or whose run can change.
@MainActor
final class FakeProjectMac {
  struct Sent {
    let command: MirrorCommandRequest.Command
    let requestID: UUID

    var name: String {
      switch command {
      case .projectsSuggest: "suggest"
      case .foldersList: "folders"
      case .projectsResolve: "resolve"
      case .projectsAdd: "add"
      case .list: "list"
      default: "other"
      }
    }
  }
  struct Lost: Error {}

  /// `desktop` is why the Mac cannot read the Desktop folder; nil when macOS allows it.
  static func store(
    sourcesIsARepository: Bool = false, protects: String? = nil, desktop: String? = "denied"
  ) -> MirrorDemoProjectStore {
    MirrorDemoProjectStore(
      home: "/Users/me",
      folders: [
        .init(path: "/Users/me/Documents", needsMac: true),
        .init(path: "/Users/me/Desktop", needsMac: true, refusal: desktop),
        .init(path: "/Users/me/Desktop/Sketches", isRepository: true),
        .init(path: "/Projects/Prowl", isRepository: true),
        .init(path: "/Projects/Kingfisher", isRepository: true),
        .init(path: "/Projects/Kingfisher/Sources", isRepository: sourcesIsARepository),
        .init(path: "/Projects/Notes", needsMac: protects == "/Projects/Notes"),
      ],
      projects: ["/Projects/Prowl"])
  }

  static func sshWorktree(root: String) -> MirrorJSON {
    .object([
      "id": .string("ssh:\(root)"), "name": .string("main"), "path": .string(root), "root_path": .string(root),
      "host": .object(["profile_id": .string("b1"), "label": .string("server")]),
    ])
  }

  var store = FakeProjectMac.store()
  /// Worktrees on other hosts that `list` reports before the projects of the store.
  var remoteWorktrees: [MirrorJSON] = []
  /// `list` reports the projects of the store.
  var listsTheStore = true
  /// `projects resolve` for these paths waits until the test releases it.
  var holds: Set<String> = []
  /// A released hold ends as if the person left the screen.
  var cancelsHeld = false
  private var held: [String: CheckedContinuation<Void, Never>] = [:]

  func isHolding(_ path: String) -> Bool { held[path] != nil }

  func release(_ path: String) {
    holds.remove(path)
    held.removeValue(forKey: path)?.resume()
  }
  private(set) var sent: [Sent] = []
  /// The next sends reach the Mac, and their answers do not arrive.
  var loseResponses = 0
  /// The next sends do not reach the Mac.
  var dropRequests = 0
  var reachable = true
  /// The answer to the next `projects add`, in place of the store's.
  var addAnswer: MirrorJSON?
  /// Reads end as if the person left the screen.
  var cancelsReads = false
  /// The next reconnect finds a Host that started again: a new run, and no retained results.
  var restartsOnReconnect = false
  private var runID = UUID()
  private var results: [UUID: MirrorJSON] = [:]

  var channel: MirrorSetupChannel {
    MirrorSetupChannel(
      send: { [self] command, requestID, run in
        if cancelsReads, run == nil { throw CancellationError() }
        if case .projectsResolve(let input) = command, holds.contains(input.path) {
          await withCheckedContinuation { held[input.path] = $0 }
          if cancelsHeld { throw CancellationError() }
        }
        if let run {
          if let bound = run.id {
            guard bound == runID else { throw MirrorHostSession.CommandFailure.hostRestarted }
          } else {
            run.id = runID
          }
        }
        sent.append(Sent(command: command, requestID: requestID))
        guard reachable else { throw Lost() }
        if dropRequests > 0 {
          dropRequests -= 1
          throw Lost()
        }
        let result = try results[requestID] ?? answer(command)
        results[requestID] = result
        if loseResponses > 0 {
          loseResponses -= 1
          throw Lost()
        }
        return result
      },
      reconnect: { [self] in
        guard reachable else { return false }
        if restartsOnReconnect {
          restartsOnReconnect = false
          runID = UUID()
          results = [:]
        }
        return true
      }
    )
  }

  private func answer(_ command: MirrorCommandRequest.Command) throws -> MirrorJSON {
    if case .projectsAdd = command, let addAnswer {
      self.addAnswer = nil
      return addAnswer
    }
    if case .list = command {
      return .object([
        "ok": .bool(true),
        "data": .object([
          "items": .array([]),
          "worktrees": .array(remoteWorktrees + (listsTheStore ? store.worktrees.map(\.json) : [])),
        ]),
      ])
    }
    let answer = store.run(command)
    return try #require(answer)
  }
}
