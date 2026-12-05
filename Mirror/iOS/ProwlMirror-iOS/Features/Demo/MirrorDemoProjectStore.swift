import Foundation

/// The folders and projects of a Mac that exists only in memory: the demo Host and the UI
/// fixture (docs-ai 099). It answers the project commands in the JSON shape of the Mac's
/// `prowl` command, with the cases that a client must handle: a protected folder that the
/// Mac can or cannot read, a subfolder of a repository, a project that the Mac has, and a
/// root that changed.
struct MirrorDemoProjectStore {
  struct Folder {
    var path: String
    var isRepository = false
    /// macOS protects the folder, as Documents or Desktop: a listing does not look inside
    /// it, and a command that names it tries it.
    var needsMac = false
    /// Why the Mac cannot read the protected folder (`denied`, `no_answer`); nil when macOS
    /// allows it.
    var refusal: String? = "denied"
  }

  let home: String
  /// Every folder of the Mac; the folders above them exist too.
  private(set) var folders: [Folder]
  /// The project roots of the Mac, in the order they were added.
  private(set) var projects: [String]

  init(home: String, folders: [Folder], projects: [String]) {
    self.home = home
    self.folders = folders
    self.projects = projects
  }

  /// The demo Mac: the projects of the demo content in `~/Projects`, two more repositories
  /// there, and the protected folders of a home folder.
  static func standard(projects: [String]) -> MirrorDemoProjectStore {
    let home = "/Users/demo"
    let projectsFolder = "\(home)/Projects"
    return MirrorDemoProjectStore(
      home: home,
      folders: [
        // As on most Macs, Prowl is allowed the protected folders.
        Folder(path: "\(home)/Desktop", needsMac: true, refusal: nil),
        Folder(path: "\(home)/Documents", needsMac: true, refusal: nil),
        Folder(path: "\(home)/Downloads", needsMac: true, refusal: nil),
        Folder(path: "\(home)/Library", needsMac: true, refusal: nil),
        Folder(path: "\(home)/.config"),
        // Suggestions come newest first: the order of this list.
        Folder(path: "\(projectsFolder)/Rainbow", isRepository: true),
        Folder(path: "\(projectsFolder)/Rainbow/Sources"),
        Folder(path: "\(projectsFolder)/Rainbow/Tests"),
        Folder(path: "\(projectsFolder)/APNGKit", isRepository: true),
        Folder(path: "\(projectsFolder)/Scratch"),
        Folder(path: "\(home)/Sites/onevcat.com", isRepository: true),
      ] + projects.map { Folder(path: $0, isRepository: true) },
      projects: projects)
  }

  /// One worktree for each project, as the Mac lists a project that has no pane.
  var worktrees: [MirrorDemoContent.Worktree] {
    projects.map { MirrorDemoContent.Worktree(name: "main", path: $0, rootPath: $0) }
  }

  /// Nil when `command` is not a project command.
  mutating func run(_ command: MirrorCommandRequest.Command) -> MirrorJSON? {
    switch command {
    case .projectsSuggest: suggest()
    case .foldersList(let input): list(input.path ?? home)
    case .projectsResolve(let input): resolveAnswer(input.path)
    case .projectsAdd(let input): add(input)
    default: nil
    }
  }

  // MARK: - Commands

  private func suggest() -> MirrorJSON {
    let parents = Set(projects.map(Self.parent))
    let suggestions = folders.filter {
      $0.isRepository && !$0.needsMac && parents.contains(Self.parent($0.path)) && !projects.contains($0.path)
    }
    return Self.ok(
      "projects.suggest",
      [
        "count": .number(Double(suggestions.count)),
        "suggestions": .array(
          suggestions.map { folder in
            .object([
              "path": .string(folder.path), "name": .string(Self.name(folder.path)),
              "parent_path": .string(Self.parent(folder.path)),
            ])
          }),
      ])
  }

  private func list(_ requested: String) -> MirrorJSON {
    let command = "folders.list"
    let path = Self.trimmed(requested)
    if let refusal = refusal(command, path) { return refusal }
    let children = Set(allPaths.filter { $0 != "/" && Self.parent($0) == path })
    let entries = children.sorted { Self.name($0).localizedStandardCompare(Self.name($1)) == .orderedAscending }
      .map { child -> MirrorJSON in
        let folder = folders.first { $0.path == child }
        let needsMac = folder?.needsMac == true && !projects.contains { Self.isInside(child, $0) }
        return .object([
          "name": .string(Self.name(child)), "path": .string(child),
          "is_repository": .bool(folder?.isRepository == true), "is_accessible": .bool(!needsMac),
          "is_hidden": .bool(Self.name(child).hasPrefix(".")), "already_added": .bool(projects.contains(child)),
          "needs_mac": .bool(needsMac),
        ])
      }
    var data: [String: MirrorJSON] = [
      "path": .string(path), "home": .string(home), "entries": .array(entries), "omitted_count": .number(0),
    ]
    if path != "/" { data["parent_path"] = .string(Self.parent(path)) }
    return Self.ok(command, data)
  }

  private func resolveAnswer(_ path: String) -> MirrorJSON {
    let command = "projects.resolve"
    switch resolve(path, command: command) {
    case .root(let root): return Self.ok(command, project(requested: path, root: root))
    case .refused(let refusal): return refusal
    }
  }

  private mutating func add(_ input: MirrorCommandRequest.ProjectAdd) -> MirrorJSON {
    let command = "projects.add"
    let root: Root
    switch resolve(input.path, command: command) {
    case .root(let resolved): root = resolved
    case .refused(let refusal): return refusal
    }
    guard root.path == input.expectedRoot else {
      return Self.failure(
        command, "PROJECT_TARGET_CHANGED", "The folder makes another project now.",
        details: ["expected_root": .string(input.expectedRoot), "root": .string(root.path)])
    }
    var data = project(requested: input.path, root: root)
    if !projects.contains(root.path) { projects.append(root.path) }
    data["worktree_id"] = .string(root.path)
    return Self.ok(command, data)
  }

  // MARK: - Folders

  private struct Root {
    let path: String
    let isRepository: Bool
  }

  private enum Resolution {
    case root(Root)
    case refused(MirrorJSON)
  }

  /// The project that `path` makes: its repository, else the folder itself.
  private func resolve(_ requested: String, command: String) -> Resolution {
    let path = Self.trimmed(requested)
    if let refusal = refusal(command, path) { return .refused(refusal) }
    let repository = folders.filter { $0.isRepository && Self.isInside(path, $0.path) }
      .max { $0.path.count < $1.path.count }
    return .root(Root(path: repository?.path ?? path, isRepository: repository != nil))
  }

  /// The refusal for a path that is not absolute, not a folder, or in a protected folder
  /// that the Mac cannot read.
  private func refusal(_ command: String, _ path: String) -> MirrorJSON? {
    guard path.hasPrefix("/") else { return Self.failure(command, "INVALID_ARGUMENT", "The path is not absolute.") }
    if let protected = folders.first(where: { $0.needsMac && Self.isInside(path, $0.path) }),
      let reason = protected.refusal, !projects.contains(where: { Self.isInside(path, $0) })
    {
      return Self.failure(
        command, "FOLDER_NEEDS_MAC", "macOS does not let Prowl read this folder.",
        details: ["path": .string(protected.path), "reason": .string(reason)])
    }
    guard allPaths.contains(path) else { return Self.failure(command, "PATH_NOT_FOUND", "No folder is at this path.") }
    return nil
  }

  private func project(requested: String, root: Root) -> [String: MirrorJSON] {
    [
      "requested_path": .string(requested), "root": .string(root.path), "name": .string(Self.name(root.path)),
      "kind": .string(root.isRepository ? "git" : "plain"), "already_added": .bool(projects.contains(root.path)),
    ]
  }

  /// The folders, the folders above them, and the home folder.
  private var allPaths: Set<String> {
    var paths: Set<String> = ["/"]
    for path in folders.map(\.path) + projects + [home] {
      var current = path
      while current != "/", paths.insert(current).inserted { current = Self.parent(current) }
    }
    return paths
  }

  private static func isInside(_ path: String, _ folder: String) -> Bool {
    path == folder || path.hasPrefix(folder + "/")
  }

  private static func trimmed(_ path: String) -> String {
    var path = path
    while path.count > 1, path.hasSuffix("/") { path.removeLast() }
    return path
  }

  private static func name(_ path: String) -> String { URL(fileURLWithPath: path).lastPathComponent }

  private static func parent(_ path: String) -> String {
    let parent = URL(fileURLWithPath: trimmed(path)).deletingLastPathComponent().path
    return trimmed(parent.isEmpty ? "/" : parent)
  }

  // MARK: - JSON

  private static func ok(_ command: String, _ data: [String: MirrorJSON]) -> MirrorJSON {
    .object(["ok": .bool(true), "command": .string(command), "data": .object(data)])
  }

  private static func failure(
    _ command: String, _ code: String, _ message: String, details: [String: MirrorJSON]? = nil
  ) -> MirrorJSON {
    var error: [String: MirrorJSON] = ["code": .string(code), "message": .string(message)]
    if let details { error["details"] = .object(details) }
    return .object(["ok": .bool(false), "command": .string(command), "error": .object(error)])
  }
}
