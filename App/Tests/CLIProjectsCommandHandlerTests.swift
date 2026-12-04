import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// `projects resolve`, `projects add`, `projects suggest` and `folders list` (docs-ai 099 B2).
@MainActor
struct CLIProjectsCommandHandlerTests {
  private let home: String
  private let project: String
  private let fileManager = FileManager.default

  init() throws {
    let folder = fileManager.temporaryDirectory.appending(path: "prowl-projects-\(UUID().uuidString)")
    try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
    home = folder.realPath.path(percentEncoded: false).trimmingTrailingSlash
    project = "\(home)/code/app"
    try fileManager.createDirectory(atPath: "\(project)/Sources", withIntermediateDirectories: true)
    try fileManager.createDirectory(atPath: "\(home)/Documents/secret", withIntermediateDirectories: true)
  }

  /// The app side of the handler, in memory.
  @MainActor
  final class AppStub {
    var projectRoots: [String] = []
    var isReady = true
    var started: [(UUID, URL)] = []
    var outcomes: [UUID: [RepositoryAddOutcome]] = [:]
    var consumed: [UUID] = []
    var worktreeIDs: [String: String] = [:]
    var loadFailures: [String: String] = [:]
    /// What the add does when it starts: by default it saves the folder and loads it.
    var onStart: (AppStub, UUID, URL) -> Void = { stub, id, url in
      let path = url.path(percentEncoded: false).trimmingTrailingSlash
      let entry = PersistedRepositoryEntry(path: path, kind: .git)
      let wasThere = stub.projectRoots.contains(path)
      stub.outcomes[id] = [
        RepositoryAddOutcome(requestedPath: path, status: wasThere ? .alreadyAdded(entry) : .added(entry))
      ]
      stub.projectRoots.append(path)
      stub.worktreeIDs[path] = path
    }
  }

  private func makeHandler(_ stub: AppStub, root: String? = nil) -> ProjectsCommandHandler {
    let resolvedRoot = root
    return ProjectsCommandHandler(
      environment: .init(
        home: home,
        projectRoots: { stub.projectRoots },
        isReady: { stub.isReady },
        resolveAdd: { url in
          let path = url.path(percentEncoded: false).trimmingTrailingSlash
          return RepositoryAddResolution(
            requestedPath: path, entry: PersistedRepositoryEntry(path: resolvedRoot ?? path, kind: .git))
        },
        startBackgroundAdd: { id, url in
          stub.started.append((id, url))
          stub.onStart(stub, id, url)
        },
        backgroundAddOutcomes: { stub.outcomes[$0] },
        consumeBackgroundAddOutcomes: { stub.consumed.append($0) },
        worktreeID: { stub.worktreeIDs[$0] },
        loadFailure: { stub.loadFailures[$0] },
        sleep: { _ in await Task.yield() },
        pollInterval: .zero,
        folderTimeout: .seconds(10),
        addTimeout: .milliseconds(200)
      )
    )
  }

  private func send(_ handler: ProjectsCommandHandler, _ command: Command) async -> CommandResponse {
    await handler.handle(envelope: CommandEnvelope(output: .json, command: command))
  }

  private func decode<T: Decodable>(_ type: T.Type, _ response: CommandResponse) throws -> T {
    try JSONDecoder().decode(T.self, from: try #require(response.data).bytes)
  }

  @Test func resolveReportsTheRootAndWhetherTheMacHasIt() async throws {
    let stub = AppStub()
    let handler = makeHandler(stub, root: project)

    let response = await send(handler, .projectsResolve(ProjectsResolveInput(path: "\(project)/Sources")))

    #expect(response.ok)
    #expect(response.schemaVersion == "prowl.cli.projects.resolve.v1")
    let payload = try decode(ProjectsCommandProject.self, response)
    #expect(payload.root == project)
    #expect(payload.name == "app")
    #expect(payload.kind == "git")
    #expect(!payload.alreadyAdded)
    #expect(stub.started.isEmpty)
  }

  @Test func aProtectedFolderNeedsTheMac() async throws {
    let handler = makeHandler(AppStub())

    let response = await send(handler, .projectsResolve(ProjectsResolveInput(path: "\(home)/Documents/secret")))

    #expect(!response.ok)
    #expect(response.error?.code == CLIErrorCode.folderNeedsMac)
    let details = try JSONDecoder().decode(
      ProjectsFolderNeedsMacDetails.self, from: try #require(response.error?.details).bytes)
    #expect(details.path == "\(home)/Documents")
  }

  @Test func aRepositoryRootInAProtectedLocationNeedsTheMac() async {
    let handler = makeHandler(AppStub(), root: "\(home)/Documents")

    let response = await send(handler, .projectsResolve(ProjectsResolveInput(path: project)))

    #expect(response.error?.code == CLIErrorCode.folderNeedsMac)
  }

  @Test func pathsThatAreNotFoldersFail() async {
    let handler = makeHandler(AppStub())
    fileManager.createFile(atPath: "\(home)/notes.txt", contents: Data())

    #expect(
      await send(handler, .projectsResolve(ProjectsResolveInput(path: "\(home)/missing"))).error?.code
        == CLIErrorCode.pathNotFound)
    #expect(
      await send(handler, .projectsResolve(ProjectsResolveInput(path: "\(home)/notes.txt"))).error?.code
        == CLIErrorCode.pathNotDirectory)
    #expect(
      await send(handler, .projectsResolve(ProjectsResolveInput(path: "code/app"))).error?.code
        == CLIErrorCode.invalidArgument)
  }

  @Test func addAddsInTheBackgroundAndReturnsTheWorktree() async throws {
    let stub = AppStub()
    let handler = makeHandler(stub, root: project)

    let response = await send(
      handler, .projectsAdd(ProjectsAddInput(path: "\(project)/Sources", expectedRoot: project)))

    #expect(response.ok, "\(String(describing: response.error))")
    let payload = try decode(ProjectsCommandProject.self, response)
    #expect(payload.root == project)
    #expect(payload.worktreeID == project)
    #expect(!payload.alreadyAdded)
    #expect(stub.started.map { $0.1.path(percentEncoded: false).trimmingTrailingSlash } == [project])
    for _ in 0..<20 { await Task.yield() }
    #expect(stub.consumed == stub.started.map(\.0))
  }

  @Test func aRepeatedAddReportsThatTheMacHadIt() async throws {
    let stub = AppStub()
    stub.projectRoots = [project]
    stub.worktreeIDs[project] = project
    let handler = makeHandler(stub, root: project)

    let response = await send(handler, .projectsAdd(ProjectsAddInput(path: project)))

    let payload = try decode(ProjectsCommandProject.self, response)
    #expect(payload.alreadyAdded)
  }

  @Test func addRefusesAnotherRootThanTheCallerSaw() async throws {
    let stub = AppStub()
    let handler = makeHandler(stub, root: project)

    let response = await send(
      handler, .projectsAdd(ProjectsAddInput(path: "\(project)/Sources", expectedRoot: "\(project)/Sources")))

    #expect(response.error?.code == CLIErrorCode.projectTargetChanged)
    let details = try JSONDecoder().decode(
      ProjectsTargetChangedDetails.self, from: try #require(response.error?.details).bytes)
    #expect(details.root == project)
    #expect(stub.started.isEmpty)
  }

  @Test func aFailedAddReportsItsMessageAndTakesTheOutcome() async {
    let stub = AppStub()
    stub.onStart = { stub, id, url in
      stub.outcomes[id] = [
        RepositoryAddOutcome(
          requestedPath: url.path(percentEncoded: false), status: .failed("app: The disk is full."))
      ]
    }
    let handler = makeHandler(stub, root: project)

    let response = await send(handler, .projectsAdd(ProjectsAddInput(path: project)))

    #expect(response.error?.code == CLIErrorCode.projectsFailed)
    #expect(response.error?.message == "app: The disk is full.")
    for _ in 0..<20 { await Task.yield() }
    #expect(stub.consumed.count == 1)
  }

  @Test func addWaitsForTheLaunchLoadAndTimesOut() async {
    let stub = AppStub()
    stub.isReady = false
    let handler = makeHandler(stub, root: project)

    let response = await send(handler, .projectsAdd(ProjectsAddInput(path: project)))

    #expect(response.error?.code == CLIErrorCode.projectsFailed)
    #expect(stub.started.isEmpty)
  }

  @Test func addTakesTheOutcomeAlsoWhenTheLoadTimesOut() async {
    let stub = AppStub()
    stub.onStart = { stub, id, url in
      let path = url.path(percentEncoded: false).trimmingTrailingSlash
      stub.outcomes[id] = [
        RepositoryAddOutcome(
          requestedPath: path, status: .added(PersistedRepositoryEntry(path: path, kind: .git)))
      ]
    }
    let handler = makeHandler(stub, root: project)

    let response = await send(handler, .projectsAdd(ProjectsAddInput(path: project)))

    #expect(response.error?.code == CLIErrorCode.projectsFailed)
    for _ in 0..<20 { await Task.yield() }
    #expect(stub.consumed.count == 1)
  }

  @Test func foldersListMarksTheProjectsTheMacHas() async throws {
    let stub = AppStub()
    stub.projectRoots = [project]
    let handler = makeHandler(stub)

    let response = await send(handler, .foldersList(FoldersListInput(path: "\(home)/code")))

    let payload = try decode(FoldersListCommandPayload.self, response)
    #expect(payload.path == "\(home)/code")
    #expect(payload.parentPath == home)
    #expect(payload.home == home)
    #expect(payload.entries.map(\.name) == ["app"])
    #expect(payload.entries.first?.alreadyAdded == true)
  }

  @Test func foldersListWithoutAPathListsTheHomeFolder() async throws {
    let handler = makeHandler(AppStub())

    let response = await send(handler, .foldersList(FoldersListInput()))

    let payload = try decode(FoldersListCommandPayload.self, response)
    #expect(payload.path == home)
    #expect(payload.entries.first { $0.name == "Documents" }?.needsMac == true)
  }

  @Test func suggestListsRepositoriesNextToTheProjects() async throws {
    try fileManager.createDirectory(atPath: "\(home)/code/lib/.git", withIntermediateDirectories: true)
    let stub = AppStub()
    stub.projectRoots = [project]
    let handler = makeHandler(stub)

    let response = await send(handler, .projectsSuggest(ProjectsSuggestInput()))

    let payload = try decode(ProjectsSuggestCommandPayload.self, response)
    #expect(payload.suggestions.map(\.path) == ["\(home)/code/lib"])
    #expect(payload.suggestions.first?.modifiedAt != nil)
  }
}

extension String {
  fileprivate nonisolated var trimmingTrailingSlash: String {
    count > 1 && hasSuffix("/") ? String(dropLast()) : self
  }
}

extension URL {
  /// The path with every link resolved. `resolvingSymlinksInPath()` drops `/private`.
  fileprivate nonisolated var realPath: URL {
    guard let resolved = realpath(path(percentEncoded: false), nil) else { return self }
    defer { free(resolved) }
    return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
  }
}
