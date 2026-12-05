import ConcurrencyExtras
import Foundation
import ProwlCLIShared
import Testing

@testable import Prowl

/// Remote project setup through the Mirror command service (docs-ai 099 C1b), with the real
/// `projects` handler behind the router and the app side in memory.
@MainActor
struct MirrorProjectSetupTests {
  private let phone = MirrorCommandDevice(id: UUID(), name: "iPhone")
  private let home: String
  private let project: String
  private let fileManager = FileManager.default

  init() throws {
    let folder = fileManager.temporaryDirectory.appending(path: "prowl-mirror-projects-\(UUID().uuidString)")
    try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
    guard let resolved = realpath(folder.path(percentEncoded: false), nil) else {
      throw CocoaError(.fileNoSuchFile)
    }
    home = String(cString: resolved)
    free(resolved)
    project = "\(home)/code/app"
    try fileManager.createDirectory(atPath: "\(project)/.git", withIntermediateDirectories: true)
    try fileManager.createDirectory(atPath: "\(home)/Documents/secret", withIntermediateDirectories: true)
  }

  /// The app side of the `projects` handler: the saved roots and the background add.
  @MainActor
  final class AppStub {
    var projectRoots: [String] = []
    var adds: [PersistedRepositoryEntry] = []
    var outcomes: [UUID: [RepositoryAddOutcome]] = [:]
    /// The load of an added project fails with this message.
    var loadFailure: String?
    /// The add fails before it stores anything, with this message.
    var addFailure: String?
    /// Holds the save until the test calls it. The time then moves past the add timeout, so
    /// the add times out after the save started, however long the folder took to resolve.
    var holdsSave = false
    var heldSave: (() -> Void)?
    /// The time that the handler reads. It moves only when the stub moves it.
    let now = LockIsolated(ContinuousClock.now)
  }

  /// The path as the saved list stores it (`/var` for `/private/var`, a trailing slash).
  private func stored(_ path: String) -> String {
    RepositoryEntryNormalizer.normalize([PersistedRepositoryEntry(path: path, kind: .git)]).first?.path ?? path
  }

  private func makeService(_ stub: AppStub) -> MirrorCommandService {
    let addTimeout = Duration.seconds(30)
    // macOS denies this app the Documents folder of the test home.
    var fileSystem = LocalFileSystem.live
    let live = LocalFileSystem.live
    let documents = "\(home)/Documents"
    fileSystem.open = { $0 == documents ? .denied : live.open($0) }
    let handler = ProjectsCommandHandler(
      environment: .init(
        home: home,
        fileSystem: fileSystem,
        projectRoots: { stub.projectRoots },
        isReady: { true },
        resolveAdd: { url in
          let path = String(url.path(percentEncoded: false).dropLast(url.hasDirectoryPath ? 1 : 0))
          return RepositoryAddResolution(requestedPath: path, entry: PersistedRepositoryEntry(path: path, kind: .git))
        },
        startBackgroundAdd: { id, entry in
          // The app tells `BackgroundRepositoryAddEvents` when the save ends, as the add does.
          if let failure = stub.addFailure {
            let outcomes = [RepositoryAddOutcome(requestedPath: entry.path, status: .failed(failure))]
            stub.outcomes[id] = outcomes
            BackgroundRepositoryAddEvents.saved(id, outcomes: outcomes)
            return
          }
          let save = {
            stub.adds.append(entry)
            let wasThere = stub.projectRoots.contains(entry.path)
            let outcomes = [
              RepositoryAddOutcome(requestedPath: entry.path, status: wasThere ? .alreadyAdded(entry) : .added(entry))
            ]
            stub.outcomes[id] = outcomes
            if !wasThere { stub.projectRoots.append(entry.path) }
            BackgroundRepositoryAddEvents.saved(id, outcomes: outcomes)
          }
          if stub.holdsSave {
            stub.heldSave = save
            stub.now.withValue { $0 = $0.advanced(by: addTimeout) }
          } else {
            save()
          }
        },
        backgroundAddOutcomes: { stub.outcomes[$0] },
        consumeBackgroundAddOutcomes: { stub.outcomes[$0] = nil },
        worktreeID: { stub.loadFailure == nil && stub.projectRoots.contains($0) ? $0 : nil },
        loadFailure: { stub.projectRoots.contains($0) ? stub.loadFailure : nil },
        sleep: { _ in await Task.yield() },
        now: { [now = stub.now] in now.value },
        pollInterval: .zero,
        addTimeout: addTimeout
      )
    )
    return MirrorCommandService(router: CLICommandRouter(projectsHandler: handler))
  }

  private func request(_ command: MirrorCommandRequest.Command, id: UUID = UUID()) -> MirrorCommandRequest {
    MirrorCommandRequest(requestID: id, request: .init(command: command))
  }

  private final class Changes {
    var items: [(MirrorRemoteChange, MirrorCommandDevice?)] = [] {
      didSet {
        if !items.isEmpty, let waiter {
          self.waiter = nil
          waiter.resume()
        }
      }
    }
    private var waiter: CheckedContinuation<Void, Never>?

    /// Returns when there is a change. The service reports a change in a task of its own.
    func first() async {
      guard items.isEmpty else { return }
      await withCheckedContinuation { waiter = $0 }
    }
  }

  private func record(_ service: MirrorCommandService) -> Changes {
    let changes = Changes()
    service.onRemoteChange = { change, device in changes.items.append((change, device)) }
    return changes
  }

  private func send(
    _ service: MirrorCommandService, _ message: MirrorCommandRequest, device: MirrorCommandDevice? = nil
  ) async throws -> CommandResponse {
    try await service.execute(message, device: device ?? phone).response.decode(CommandResponse.self)
  }

  @Test func addAddsOnceAndTellsTheMac() async throws {
    let stub = AppStub()
    let service = makeService(stub)
    let changes = record(service)
    let add = request(.projectsAdd(.init(path: project, expectedRoot: stored(project))))

    let first = try await send(service, add)
    // The response was lost: the client repeats the request with its ID.
    let repeated = try await send(service, add)

    #expect(first.command == "projects.add")
    let payload = try #require(first.data).decode(as: ProjectsCommandProject.self)
    #expect(payload.root == stored(project))
    #expect(payload.worktreeID == stored(project))
    #expect(!payload.alreadyAdded)
    #expect(try #require(repeated.data).decode(as: ProjectsCommandProject.self) == payload)
    #expect(stub.adds.count == 1)
    #expect(changes.items.count == 1)
    #expect(changes.items.first?.0 == .projectAdded(name: "app"))
    #expect(changes.items.first?.1 == phone)
  }

  /// The Mac stored the project, but it did not load: the add fails for the device, and the
  /// Mac still shows the change once.
  @Test func aProjectThatWasStoredButDidNotLoadShowsTheToastOnce() async throws {
    let stub = AppStub()
    stub.loadFailure = "Git is unavailable."
    let service = makeService(stub)
    let changes = record(service)
    let add = request(.projectsAdd(.init(path: project, expectedRoot: stored(project))))

    let first = try await send(service, add)
    let repeated = try await send(service, add)

    #expect(first.ok == false)
    #expect(first.error?.code == CLIErrorCode.projectsFailed)
    let details = try #require(first.error?.details).decode(as: ProjectsAddedDetails.self)
    #expect(details.root == stored(project))
    #expect(details.added)
    #expect(repeated.error?.message == first.error?.message)
    #expect(stub.adds.count == 1)
    #expect(changes.items.map(\.0) == [.projectAdded(name: "app")])
  }

  /// The command answers before the save ends, and the device repeats the request. The
  /// project is written once, and the Mac shows the change once, when the save ends.
  @Test(.timeLimit(.minutes(1))) func aSaveThatEndsAfterTheAnswerShowsTheToastOnce() async throws {
    let stub = AppStub()
    stub.holdsSave = true
    let service = makeService(stub)
    let changes = record(service)
    let add = request(.projectsAdd(.init(path: project, expectedRoot: stored(project))))

    let first = try await send(service, add)
    let repeated = try await send(service, add)
    #expect(first.ok == false)
    #expect(repeated.error?.message == first.error?.message)
    #expect(changes.items.isEmpty)

    let finishSave = try #require(stub.heldSave)
    finishSave()
    await changes.first()
    for _ in 0..<20 { await Task.yield() }
    #expect(stub.adds.count == 1)
    #expect(changes.items.map(\.0) == [.projectAdded(name: "app")])
    #expect(changes.items.first?.1 == phone)
  }

  @Test func anAddThatStoredNothingShowsNoToast() async throws {
    let stub = AppStub()
    stub.addFailure = "The disk is full."
    let service = makeService(stub)
    let changes = record(service)

    let response = try await send(
      service, request(.projectsAdd(.init(path: project, expectedRoot: stored(project)))))

    #expect(response.ok == false)
    #expect(response.error?.details == nil)
    #expect(changes.items.isEmpty)
  }

  @Test func aProjectTheMacHadAddsNothingAndShowsNoToast() async throws {
    let stub = AppStub()
    stub.projectRoots = [stored(project)]
    let service = makeService(stub)
    let changes = record(service)

    let response = try await send(
      service, request(.projectsAdd(.init(path: project, expectedRoot: stored(project)))))

    #expect(try #require(response.data).decode(as: ProjectsCommandProject.self).alreadyAdded)
    #expect(changes.items.isEmpty)
  }

  @Test func aRetainedAddAnswersOnlyTheDeviceThatSentIt() async throws {
    let stub = AppStub()
    let service = makeService(stub)
    let add = request(.projectsAdd(.init(path: project, expectedRoot: stored(project))))
    _ = try await send(service, add)

    let stolen = try await send(service, add, device: MirrorCommandDevice(id: UUID(), name: "iPad"))

    #expect(stolen.ok == false)
    #expect(stolen.error?.code == "REMOTE_COMMAND_REJECTED")
    #expect(stub.adds.count == 1)
  }

  @Test func readsKeepNoReceiptAndAProtectedFolderNeedsTheMac() async throws {
    let stub = AppStub()
    stub.projectRoots = [project]
    let service = makeService(stub)
    let id = UUID()

    let list = try await send(service, request(.foldersList(.init(path: "\(home)/code")), id: id))
    let resolve = try await send(service, request(.projectsResolve(.init(path: "\(home)/Documents/secret")), id: id))
    let suggest = try await send(service, request(.projectsSuggest(.init())))

    // A read under a request ID does not keep it: the next read with that ID runs.
    #expect(list.command == "folders.list")
    #expect(try #require(list.data).decode(as: FoldersListCommandPayload.self).entries.map(\.name) == ["app"])
    #expect(resolve.command == "projects.resolve")
    #expect(resolve.error?.code == CLIErrorCode.folderNeedsMac)
    #expect(suggest.ok)
  }

  @Test func aPathThatIsNotAbsoluteIsRefused() async throws {
    let stub = AppStub()
    let service = makeService(stub)

    let relative = try await send(service, request(.projectsResolve(.init(path: "code/app"))))
    let add = try await send(service, request(.projectsAdd(.init(path: project, expectedRoot: "app"))))
    let list = try await send(service, request(.foldersList(.init(path: "~/code"))))

    for response in [relative, add, list] {
      #expect(response.ok == false)
      #expect(response.error?.code == "REMOTE_COMMAND_REJECTED")
    }
    #expect(stub.adds.isEmpty)
  }

  @Test func theWireFormHasTheKeysOfTheCLIInput() throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    #expect(
      String(
        data: try encoder.encode(MirrorCommandRequest.Command.projectsAdd(.init(path: "/a/b", expectedRoot: "/a"))),
        encoding: .utf8)
        == #"{"projectsAdd":{"_0":{"expected_root":"\/a","path":"\/a\/b"}}}"#)
    #expect(
      String(data: try encoder.encode(MirrorCommandRequest.Command.foldersList(.init())), encoding: .utf8)
        == #"{"foldersList":{"_0":{}}}"#)
    let request = MirrorCommandRequest.Request(command: .projectsAdd(.init(path: "/a/b", expectedRoot: "/a")))
    let envelope = try JSONDecoder().decode(CommandEnvelope.self, from: JSONEncoder().encode(request))
    guard case .projectsAdd(let input) = envelope.command else {
      Issue.record("The wire form did not decode as projects.add")
      return
    }
    #expect(input == ProjectsAddInput(path: "/a/b", expectedRoot: "/a"))
  }

  @Test func aRemoteAddWithoutTheExpectedRootOrWithAnotherKeyDoesNotDecode() throws {
    for body in [
      #"{"projectsAdd":{"_0":{"path":"/a/b"}}}"#,
      #"{"projectsAdd":{"_0":{"path":"/a/b","expected_root":"/a","clone":"https://x"}}}"#,
      #"{"foldersList":{"_0":{"path":"/a","show_files":true}}}"#,
      #"{"projectsResolve":{"_0":{"path":"/a","follow":false}}}"#,
      #"{"projectsSuggest":{"_0":{"limit":10}}}"#,
    ] {
      #expect(throws: (any Error).self) {
        try JSONDecoder().decode(MirrorCommandRequest.Command.self, from: Data(body.utf8))
      }
    }
  }
}
