import Foundation

/// Lets a Mission member commit in its own worktree from the sandbox of Codex (docs-ai 103.045).
///
/// The sandbox `workspace-write` permits the files of the worktree, but not its Git data. `git commit` thus fails.
nonisolated enum CodexGitAllowance {
  /// Stands in the typed command. The real value has the paths, and rides in the environment of the pane.
  static let placeholder = "sandbox_workspace_write.writable_roots=[]"

  /// The value replaces the list of the person, so it starts with the folders of that list.
  static func applying(
    paths: [String], keeping writableRoots: [String], to invocation: AgentInvocation, promptArgumentIndex: Int?
  ) -> AgentHookPreparedInvocation? {
    let roots = writableRoots + paths.filter { !writableRoots.contains($0) }
    // A JSON string is also a TOML string.
    guard
      let data = try? JSONSerialization.data(withJSONObject: roots, options: .withoutEscapingSlashes),
      let list = String(data: data, encoding: .utf8)
    else { return nil }
    var arguments = invocation.arguments
    let index = ManagedHookSettings.insertionIndex(promptArgumentIndex: promptArgumentIndex, arguments: arguments)
    arguments.insert(contentsOf: ["-c", placeholder], at: index)
    return AgentHookPreparedInvocation(
      invocation: AgentInvocation(executable: invocation.executable, arguments: arguments),
      argumentValues: [index + 1: "sandbox_workspace_write.writable_roots=\(list)"])
  }

  static func isSameFolder(_ first: URL, _ second: URL) -> Bool {
    canonical(first.path(percentEncoded: false)) == canonical(second.path(percentEncoded: false))
  }

  /// What a commit and a new branch write. Empty when the folder is not the top of a worktree, or when its Git data
  /// does not clearly belong to it.
  static func paths(in worktree: URL) async -> [String] {
    let path = worktree.path(percentEncoded: false)
    let arguments = [
      "-C", path, "rev-parse", "--path-format=absolute", "--show-toplevel", "--git-dir", "--git-common-dir",
    ]
    guard let git = try? await GitExecutableResolver.shared.resolve(),
      let output = try? await git.run(arguments, localRefsOnly: true, shell: .live)
    else { return [] }
    let lines = output.stdout.split(separator: "\n").map(String.init)
    // A folder inside of a repository must not open the data of that repository.
    guard lines.count == 3, canonical(lines[0]) == canonical(path) else { return [] }
    return paths(top: lines[0], gitDirectory: lines[1], commonDirectory: lines[2])
  }

  private static func paths(top: String, gitDirectory: String, commonDirectory: String) -> [String] {
    // The main checkout has its index and HEAD beside the hooks and the configuration. Git makes a lock file for each
    // of them there, so only the full folder is enough.
    // A Git folder in a different place, as of a submodule, can also belong to a different checkout.
    guard gitDirectory != commonDirectory else {
      return canonical(gitDirectory) == "\(canonical(top))/.git" ? [gitDirectory] : []
    }
    // The agent can write the files that name the two folders. They must not lead to a different repository.
    let name = URL(filePath: gitDirectory).lastPathComponent
    guard canonical(gitDirectory) == "\(canonical(commonDirectory))/worktrees/\(name)",
      isRegistered(top: top, gitDirectory: gitDirectory)
    else { return [] }
    // Without the common hooks and the common configuration, which Git uses outside of the sandbox too.
    let shared = ["objects", "refs", "logs", "packed-refs", "packed-refs.lock", "packed-refs.new"]
      .map { "\(commonDirectory)/\($0)" }
    // Codex opens the target of a link.
    guard !shared.contains(where: { (try? FileManager.default.destinationOfSymbolicLink(atPath: $0)) != nil })
    else { return [] }
    return [gitDirectory] + shared
  }

  /// Whether the Git folder names this worktree as its own. The copy of a worktree uses the Git folder of the original.
  private static func isRegistered(top: String, gitDirectory: String) -> Bool {
    let folder = URL(filePath: gitDirectory, directoryHint: .isDirectory)
    guard let text = try? String(contentsOf: folder.appending(path: "gitdir"), encoding: .utf8) else { return false }
    // Git can also save a relative path.
    let file = URL(filePath: text.trimmingCharacters(in: .newlines), relativeTo: folder).standardizedFileURL
    return file.lastPathComponent == ".git"
      && canonical(file.deletingLastPathComponent().path(percentEncoded: false)) == canonical(top)
  }

  private static func canonical(_ path: String) -> String {
    PathPolicy.trimmingTrailingSlashes(GitClient.canonicalWorktreePath(path))
  }
}
