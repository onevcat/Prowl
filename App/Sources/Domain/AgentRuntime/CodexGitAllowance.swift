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

  /// What a commit and a new branch write. Empty when the folder is not the top of a worktree.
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
    return paths(gitDirectory: lines[1], commonDirectory: lines[2])
  }

  static func paths(gitDirectory: String, commonDirectory: String) -> [String] {
    // The main checkout has its index and HEAD beside the hooks and the configuration. Git makes a lock file for each
    // of them there, so only the full folder is enough.
    guard gitDirectory != commonDirectory else { return [gitDirectory] }
    // The agent can write the file that names the common folder. It must not lead to a different repository.
    let worktrees = URL(filePath: gitDirectory).deletingLastPathComponent()
    guard worktrees.lastPathComponent == "worktrees",
      canonical(worktrees.deletingLastPathComponent().path(percentEncoded: false)) == canonical(commonDirectory)
    else { return [] }
    // Without the hooks and the configuration, which Git uses outside of the sandbox too.
    let shared = ["objects", "refs", "logs", "packed-refs", "packed-refs.lock", "packed-refs.new"]
    return [gitDirectory] + shared.map { "\(commonDirectory)/\($0)" }
  }

  private static func canonical(_ path: String) -> String {
    PathPolicy.trimmingTrailingSlashes(GitClient.canonicalWorktreePath(path))
  }
}
