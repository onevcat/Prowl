// ProwlCLI/Output/OutputRenderer+Sync.swift
// Text output of `prowl sync` (docs-ai 102).

import Foundation
import ProwlCLIShared

extension OutputRenderer {
  static func syncText(_ payload: SyncCommandPayload) -> String {
    switch payload {
    case .status(let status): syncStatusText(status)
    case .setup(let setup): syncSetupText(setup)
    case .disconnect(let disconnect): syncDisconnectText(disconnect)
    }
  }

  static func syncStatusText(_ status: SyncStatusPayload) -> String {
    var lines: [String] = []
    switch status.state {
    case .notSetUp:
      lines.append("\("Not set up".yellow)  \(status.configPath.dim)")
      lines.append(
        status.fileCount == 0
          ? "config/ has no files yet."
          : "config/ has \(status.fileCount) \(status.fileCount == 1 ? "item" : "items") and is not in Git yet.")
      lines.append("Connect it with `prowl sync setup git <remote-url>`.")
    case .notConnected:
      lines.append("\("Git repository, not connected".yellow)  \(status.configPath.dim)")
      lines.append("Connect it with `prowl sync setup git <remote-url>`.")
    case .connected:
      lines.append("\("Connected".green)  \(status.configPath.dim)")
    }
    if let origin = status.origin { lines.append("Remote:   \(origin)") }
    if let branch = status.branch { lines.append("Branch:   \(branch)") }
    if let remote = status.remote { lines.append("Remote state: \(syncRemoteText(remote))") }
    switch status.pending {
    case .firstPush: lines.append("Not pushed yet: `prowl sync` pushes this Mac's settings.")
    case .firstMerge: lines.append("First merge pending: `prowl sync` merges the two sets of settings.")
    case nil: break
    }
    if let operation = status.gitOperation { lines.append("In progress: \(operation)".yellow) }
    if !status.unmergedPaths.isEmpty {
      lines.append("Conflicts:".red)
      lines += status.unmergedPaths.map { "  \($0)" }
    }
    if !status.changedPaths.isEmpty {
      lines.append("Changed on this Mac: \(status.changedPaths.count)")
      lines += status.changedPaths.prefix(10).map { "  \($0.dim)" }
      if status.changedPaths.count > 10 { lines.append("  …".dim) }
    }
    if let lastRun = status.lastRun {
      let stamp = ISO8601DateFormatter().string(from: lastRun.finishedAt)
      let result = lastRun.errorCode.map { "\(lastRun.result) (\($0))" } ?? lastRun.result
      lines.append("Last run: \(lastRun.action) \(result) at \(stamp)".dim)
    }
    lines += status.warnings.map { "warning: \($0.message)".yellow }
    return lines.joined(separator: "\n")
  }

  private static func syncRemoteText(_ remote: SyncRemoteStatus) -> String {
    switch remote.state {
    case .noOrigin:
      return "no origin".yellow
    case .unreachable:
      return "unreachable".red + (remote.errorCode.map { " (\($0))".dim } ?? "")
    case .reachable:
      var parts = [remote.branchExists == false ? "branch not on the remote yet" : "reachable"]
      if let ahead = remote.ahead, let behind = remote.behind, remote.branchExists == true {
        parts.append("\(ahead) ahead, \(behind) behind")
      }
      if let visibility = remote.visibility { parts.append(visibility.rawValue) }
      return parts.joined(separator: ", ")
    }
  }

  static func syncSetupText(_ setup: SyncSetupPayload) -> String {
    var lines: [String] = []
    lines.append(setup.dryRun ? "Setup would do:".bold : "Connected".green.bold)
    lines.append("Remote:   \(setup.remote)  \(setup.visibility.rawValue.dim)")
    lines.append("Branch:   \(setup.branch)\(setup.remoteEmpty ? "  (the remote is empty)".dim : "")")
    for step in setup.steps {
      lines.append(setup.dryRun ? "  - \(step)" : "  ✓ \(step)")
    }
    lines += setup.warnings.map { "warning: \($0.message)".yellow }
    if !setup.dryRun {
      switch (setup.choice, setup.remoteEmpty) {
      case (.merge, _): lines.append("Next: `prowl sync` merges this Mac's settings with the remote.")
      case (_, true): lines.append("Next: `prowl sync` pushes this Mac's settings.")
      default: lines.append("Next: `prowl sync` keeps this Mac and the remote in step.")
      }
    }
    return lines.joined(separator: "\n")
  }

  static func syncDisconnectText(_ disconnect: SyncDisconnectPayload) -> String {
    guard disconnect.removed else { return "Not connected: there is nothing to forget." }
    let verb = disconnect.dryRun ? "Would forget" : "Forgot"
    return "\(verb) the sync connection. \(disconnect.configPath) and its .git folder stay as they are."
  }
}
