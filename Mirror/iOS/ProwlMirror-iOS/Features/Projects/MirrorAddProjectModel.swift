import Foundation
import Observation

/// Adds a folder on the Mac as a project (docs-ai 099).
///
/// The person finds the folder in the suggestions, by browsing, or by a pasted path. The Mac
/// then says which project the folder makes, and the add sends that root back as
/// `expected_root`, so the Mac adds only the project that the person confirmed.
@MainActor
@Observable
final class MirrorAddProjectModel {
  enum Load<Value: Equatable>: Equatable {
    case loading
    case failed(String)
    case loaded(Value)
  }

  /// A Git repository next to a project of the Mac (`projects suggest`).
  nonisolated struct Suggestion: Decodable, Equatable, Identifiable {
    let path: String
    let name: String
    let parentPath: String
    var id: String { path }

    enum CodingKeys: String, CodingKey {
      case path, name
      case parentPath = "parent_path"
    }
  }

  /// One level of folders on the Mac (`folders list`).
  nonisolated struct Folder: Decodable, Equatable {
    let path: String
    let home: String
    let parentPath: String?
    let entries: [Entry]
    let omittedCount: Int

    enum CodingKeys: String, CodingKey {
      case path, home, entries
      case parentPath = "parent_path"
      case omittedCount = "omitted_count"
    }
  }

  nonisolated struct Entry: Decodable, Equatable, Identifiable {
    let name: String
    let path: String
    let isRepository: Bool
    let isAccessible: Bool
    let isHidden: Bool
    let alreadyAdded: Bool
    /// macOS protects the folder, and the listing did not look inside it. The Mac tries the
    /// folder when the person opens it (`open`).
    let needsMac: Bool
    var id: String { path }

    enum CodingKeys: String, CodingKey {
      case name, path
      case isRepository = "is_repository"
      case isAccessible = "is_accessible"
      case isHidden = "is_hidden"
      case alreadyAdded = "already_added"
      case needsMac = "needs_mac"
    }
  }

  /// The project that a folder makes (`projects resolve`, `projects add`).
  nonisolated struct Project: Decodable, Equatable {
    let requestedPath: String
    /// The repository root for a folder in a Git repository, else the folder itself.
    let root: String
    let name: String
    /// `git` or `plain`.
    let kind: String
    let alreadyAdded: Bool
    /// `projects add` only.
    let worktreeID: String?

    var isRepository: Bool { kind == "git" }

    enum CodingKeys: String, CodingKey {
      case root, name, kind
      case requestedPath = "requested_path"
      case alreadyAdded = "already_added"
      case worktreeID = "worktree_id"
    }
  }

  enum Confirmation: Equatable {
    case resolving
    case failed(String)
    /// The folder, or its repository, is in a location that macOS protects, and the Mac
    /// could not read it.
    case needsMac(Protected)
    case resolved(Project)
  }

  /// A folder that macOS protects and that the Mac could not read (`FOLDER_NEEDS_MAC`).
  struct Protected: Equatable {
    enum Reason: String, Equatable {
      /// macOS refused the read: Prowl is not allowed this folder.
      case denied
      /// The read did not return in time: macOS is probably asking on the Mac.
      case noAnswer = "no_answer"
      /// The Mac did not try the folder. A Mac before the tries answers this for every
      /// protected folder.
      case notTried = "not_tried"
    }

    let path: String
    let reason: Reason

    init(path: String, reason: Reason = .notTried) {
      self.path = path
      self.reason = reason
    }

    fileprivate init(_ rejection: MirrorSetupAnswer<some Decodable>.Rejection, requested: String) {
      path = rejection.details?.path ?? requested
      reason = rejection.details?.reason.flatMap(Reason.init(rawValue:)) ?? .notTried
    }

    var title: String {
      switch reason {
      case .denied: String(localized: "macOS Does Not Allow This Folder")
      case .noAnswer: String(localized: "The Mac Did Not Answer")
      case .notTried: String(localized: "Add This Folder on the Mac")
      }
    }

    var message: String {
      switch reason {
      case .denied:
        String(
          localized: """
            Prowl on the Mac may not read “\(path)”. Allow Prowl in System Settings › Privacy & \
            Security on the Mac: Files and Folders, or Full Disk Access for a folder of another app.
            """)
      case .noAnswer:
        String(
          localized: """
            macOS is probably asking on the Mac whether Prowl may read “\(path)”, or another \
            folder before it. Answer there, then try again.
            """)
      case .notTried:
        String(
          localized: """
            “\(path)” is in a location that macOS protects, such as Documents or Desktop. Add \
            the folder in Prowl on the Mac once.
            """)
      }
    }
  }

  /// Why a folder did not open (`open`). The screen that asked stays and shows this.
  struct OpenFailure: Equatable {
    let title: String
    let message: String

    init(title: String, message: String) {
      self.title = title
      self.message = message
    }

    init(_ protected: Protected) {
      self.init(title: protected.title, message: protected.message)
    }
  }

  /// How an open before a navigation ended.
  enum Opening: Equatable {
    /// The Mac answered: the screen can go on.
    case listed
    case failed(OpenFailure)
    /// The person left the screen that asked, or another open replaced this one.
    case abandoned
  }

  /// A project that the Mac has now.
  struct Added: Equatable {
    /// The worktree for a new session. Nil when the Mac has the project and no worktree of
    /// it is in the list yet.
    let worktreeID: String?
    let root: String
    let name: String
    /// Why the project cannot start a session yet: the Mac stored it, and its load failed.
    var problem: String?
  }

  /// Nil until the suggestions are asked for, and again after a read that was cancelled.
  private(set) var suggestions: Load<[Suggestion]>?
  /// The listings by folder; the key nil is the home folder.
  private(set) var folders: [String?: Load<Folder>] = [:]
  /// The folder that the Mac opens now, before the screen goes there (`open`).
  private(set) var openingPath: String?
  /// Counts the opens. Only the newest one that was not abandoned has a result.
  private var openCount = 0
  /// The folder that Confirm is about.
  private(set) var confirmedPath: String?
  private(set) var confirmation: Confirmation?
  private(set) var isAdding = false
  /// Why the last add did not finish. Confirm stays on screen.
  private(set) var error: String?
  /// What the person must know before the next add, such as a root that changed on the Mac.
  private(set) var notice: String?

  /// The roots of the projects on the Mac that New Session lists. Remote (SSH) projects are
  /// not start points: browsing lists the folders of the Mac.
  let knownRoots: [String]
  private let channel: MirrorSetupChannel
  /// Counts the confirmations. Only the newest one writes `confirmation`: the person can go
  /// back and pick another folder while the Mac still answers for the last one.
  private var confirmationCount = 0

  init(knownRoots: [String], channel: MirrorSetupChannel) {
    var seen: Set<String> = []
    self.knownRoots = knownRoots.map(Self.trimmed).filter { seen.insert($0).inserted }
    self.channel = channel
  }

  // MARK: Derived

  /// The folders that hold the projects of the Mac, as start points for browsing.
  var quickLinks: [String] {
    var seen: Set<String> = []
    return knownRoots.map(Self.parent).filter { $0 != "/" && seen.insert($0).inserted }
  }

  /// The home folder of the Mac, from the first listing.
  var home: String? {
    if case .loaded(let folder)? = folders[nil] { return folder.home }
    for case .loaded(let folder) in folders.values { return folder.home }
    return nil
  }

  var canAdd: Bool {
    guard case .resolved = confirmation else { return false }
    return !isAdding
  }

  /// The folder that holds the project, when New Session lists another project with the
  /// same name. Nil when the name is unique.
  func parentPathIfTheNameIsTaken(_ project: Project) -> String? {
    let taken = knownRoots.contains { root in
      !Self.samePath(root, project.root)
        && Self.name(of: root).caseInsensitiveCompare(project.name) == .orderedSame
    }
    return taken ? Self.parent(Self.trimmed(project.root)) : nil
  }

  /// The absolute path in a pasted text, or nil. `~` is the home folder of the Mac when it is
  /// known.
  func pastedPath(_ text: String) -> String? {
    var path = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if path == "~" || path.hasPrefix("~/"), let home {
      path = home + path.dropFirst()
    }
    guard path.hasPrefix("/") else { return nil }
    return Self.trimmed(path)
  }

  // MARK: Reads

  func loadSuggestions() async {
    struct Payload: Decodable { let suggestions: [Suggestion] }
    suggestions = .loading
    do {
      suggestions = .loaded(try await channel.read(.projectsSuggest(.init()), as: Payload.self).suggestions)
    } catch {
      // A read that the person left is not a failure: the next visit asks again.
      suggestions = Self.isCancellation(error) ? nil : .failed(error.localizedDescription)
    }
  }

  /// Lists one folder; nil is the home folder.
  func loadFolder(_ path: String?) async {
    folders[path] = .loading
    do {
      folders[path] = .loaded(try await channel.read(.foldersList(.init(path: path)), as: Folder.self))
    } catch {
      folders[path] = Self.isCancellation(error) ? nil : .failed(error.localizedDescription)
    }
  }

  /// Opens a folder before the screen goes there: the Mac lists it, and tries it when macOS
  /// protects it. Most people have allowed Prowl these folders on the Mac, so the try
  /// usually works. `.listed` means the listing is in `folders`.
  func open(_ path: String) async -> Opening {
    await opening(path) {
      do {
        switch try await self.ask(.foldersList(.init(path: path)), as: Folder.self) {
        case .success(let folder):
          self.folders[path] = .loaded(folder)
          return .listed
        case .rejected(let rejection) where rejection.code == "FOLDER_NEEDS_MAC":
          return .failed(OpenFailure(Protected(rejection, requested: path)))
        case .rejected(let rejection):
          return .failed(OpenFailure(title: Self.didNotOpen, message: rejection.message))
        }
      } catch {
        return Self.isCancellation(error)
          ? .abandoned : .failed(OpenFailure(title: Self.didNotOpen, message: error.localizedDescription))
      }
    }
  }

  /// Resolves a pasted path before the screen goes to Confirm. Only a project goes on: a
  /// protected folder that the Mac could not read, a path that is not a folder and a
  /// timeout are failures here, so the person stays where they typed the path.
  func openPasted(_ path: String) async -> Opening {
    await opening(path) {
      await self.resolve(path)
      guard self.confirmedPath == path else { return .abandoned }
      switch self.confirmation {
      case .resolved?: return .listed
      case .needsMac(let protected)?: return .failed(OpenFailure(protected))
      case .failed(let reason)?: return .failed(OpenFailure(title: Self.didNotOpen, message: reason))
      case .resolving?, nil: return .abandoned
      }
    }
  }

  /// The person left the screen that asked: the answer of the open in progress is dropped.
  func abandonOpen() {
    openCount += 1
    openingPath = nil
  }

  private func opening(_ path: String, _ request: () async -> Opening) async -> Opening {
    openCount += 1
    let count = openCount
    openingPath = path
    let result = await request()
    guard count == openCount else { return .abandoned }
    openingPath = nil
    return result
  }

  private static let didNotOpen = String(localized: "The Folder Did Not Open")

  /// Asks the Mac which project `path` makes. It changes nothing on the Mac.
  func resolve(_ path: String) async {
    confirmationCount += 1
    let count = confirmationCount
    confirmedPath = path
    confirmation = .resolving
    error = nil
    notice = nil
    let answer: Confirmation?
    do {
      switch try await ask(.projectsResolve(.init(path: path)), as: Project.self) {
      case .success(let project):
        answer = .resolved(project)
      case .rejected(let rejection):
        answer =
          rejection.code == "FOLDER_NEEDS_MAC"
          ? .needsMac(Protected(rejection, requested: path)) : .failed(rejection.message)
      }
    } catch {
      answer = Self.isCancellation(error) ? nil : .failed(error.localizedDescription)
    }
    guard count == confirmationCount else { return }
    confirmation = answer
  }

  // MARK: Add

  /// Adds the confirmed project. Returns it when the Mac has it, or nil when Confirm stays
  /// open: `error`, `notice` or `confirmation` then says why.
  func add() async -> Added? {
    guard canAdd, case .resolved(let project) = confirmation, let path = confirmedPath else { return nil }
    isAdding = true
    error = nil
    notice = nil
    defer { isAdding = false }
    let command = MirrorCommandRequest.Command.projectsAdd(.init(path: path, expectedRoot: project.root))
    // Each add has a new request ID; a repeat after a lost response keeps it
    // (`MirrorSetupChannel.write`). The Mac adds a root once, so a new add is safe.
    switch await channel.write(command, requestID: UUID()) {
    case .answered(let json):
      return await finish(json, path: path, expected: project)
    case .hostRestarted, .unreachable:
      return await readBack(path: path, expected: project)
    case .cancelled:
      return nil
    }
  }

  private func finish(_ json: MirrorJSON, path: String, expected: Project) async -> Added? {
    do {
      switch try MirrorSetupAnswer<Project>(json) {
      case .success(let added):
        return Added(worktreeID: added.worktreeID, root: added.root, name: added.name)
      case .rejected(let rejection):
        switch rejection.code {
        case "FOLDER_NEEDS_MAC":
          confirmation = .needsMac(Protected(rejection, requested: path))
        case "PROJECTS_FAILED" where rejection.details?.added == true:
          // The Mac stored the project and could not load it. The add is done: another add
          // would change nothing, so the sheet closes and New Session shows the message.
          return Added(
            worktreeID: nil, root: rejection.details?.root ?? expected.root,
            name: rejection.details?.name ?? expected.name, problem: rejection.message)
        case "PROJECT_TARGET_CHANGED":
          // The folder makes another project now. The person confirms that one; the next
          // add carries its root.
          await resolve(path)
          if case .resolved = confirmation { notice = Self.targetChanged }
        default:
          error = rejection.message
        }
        return nil
      }
    } catch {
      self.error = error.localizedDescription
      return nil
    }
  }

  /// The response was lost and the add cannot be repeated. The add is done only when the Mac
  /// reports the confirmed root as a project; a list that merely loads is not proof.
  private func readBack(path: String, expected: Project) async -> Added? {
    let unconfirmed = String(localized: "The Mac did not confirm the add. Check the connection, then add again.")
    guard case .success(let now)? = try? await ask(.projectsResolve(.init(path: path)), as: Project.self) else {
      error = unconfirmed
      return nil
    }
    if now.alreadyAdded, now.root == expected.root {
      // When `list` fails here, New Session finds the worktree by the root on its next load.
      return Added(worktreeID: await worktreeID(root: now.root), root: now.root, name: now.name)
    }
    if now.root != expected.root {
      confirmation = .resolved(now)
      notice = Self.targetChanged
    }
    error = unconfirmed
    return nil
  }

  /// The worktree of the project at `root` on the Mac in `list`: the main worktree, else the
  /// first. An SSH project at the same path is another project.
  private func worktreeID(root: String) async -> String? {
    struct Listing: Decodable {
      struct Item: Decodable { let worktree: MirrorLaunchWorktree }
      let items: [Item]
      let worktrees: [MirrorLaunchWorktree]?
    }
    guard let listing = try? await channel.read(.list(.init()), as: Listing.self) else { return nil }
    return MirrorLaunchWorktree.onTheMac(root: root, in: listing.worktrees ?? listing.items.map(\.worktree))?.id
  }

  private static let targetChanged = String(
    localized: "This folder belongs to another project on the Mac now. Check the project, then add again.")

  // MARK: Helpers

  private func ask<Payload: Decodable>(
    _ command: MirrorCommandRequest.Command, as type: Payload.Type
  ) async throws -> MirrorSetupAnswer<Payload> {
    try MirrorSetupAnswer<Payload>(try await channel.send(command, UUID(), nil))
  }

  private static func isCancellation(_ error: any Error) -> Bool {
    error is CancellationError || Task.isCancelled
  }

  /// A path without a trailing slash; `/` stays.
  static func trimmed(_ path: String) -> String {
    var path = path
    while path.count > 1, path.hasSuffix("/") { path.removeLast() }
    return path
  }

  static func samePath(_ first: String, _ second: String) -> Bool { trimmed(first) == trimmed(second) }

  static func name(of path: String) -> String { URL(fileURLWithPath: trimmed(path)).lastPathComponent }

  static func parent(_ path: String) -> String {
    let parent = URL(fileURLWithPath: trimmed(path)).deletingLastPathComponent().path
    return trimmed(parent.isEmpty ? "/" : parent)
  }
}
