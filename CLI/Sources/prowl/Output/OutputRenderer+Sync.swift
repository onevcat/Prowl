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
    case .pull(let transfer), .push(let transfer), .sync(let transfer): syncTransferText(transfer)
    case .abort(let abort): syncAbortText(abort)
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
    lines += syncFindingsLines(setup.findings, dryRun: setup.dryRun)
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

  static func syncTransferText(_ transfer: SyncTransferPayload) -> String {
    var lines: [String] = []
    let verb = transfer.dryRun ? "Would commit" : "Committed"
    if !transfer.committedPaths.isEmpty {
      lines.append("\(verb) \(plural(transfer.committedPaths.count, "changed file")).")
    }
    if let pull = transfer.pull {
      let would = transfer.dryRun ? "would " : ""
      switch pull.result {
      case .remoteEmpty: lines.append("Pull: the remote branch does not exist yet.")
      case .upToDate: lines.append("Pull: up to date.")
      case .fastForward:
        lines.append("Pull: \(would)take \(plural(pull.incomingCommits, "commit")) (\(plural(pull.incomingPaths.count, "file"))).")
      case .merged:
        lines.append("Pull: \(would)merge \(plural(pull.incomingCommits, "commit")) (\(plural(pull.incomingPaths.count, "file"))).")
      case .mergeCompleted: lines.append("Pull: \(transfer.dryRun ? "would complete" : "completed") the merge.")
      }
      if !pull.predictedConflicts.isEmpty {
        lines.append("Conflicts the merge would give:".yellow)
        lines += pull.predictedConflicts.map { "  \($0)" }
      }
    }
    if let push = transfer.push {
      switch push.result {
      case .pushed:
        let would = transfer.dryRun ? "Would push" : "Pushed"
        let first = push.firstPush ? " (first push)" : ""
        lines.append("Push: \(would) \(plural(push.outgoingCommits, "commit")) to \(push.destination) \(push.branch)\(first).")
      case .upToDate: lines.append("Push: up to date.")
      case .nothingToPush: lines.append("Push: nothing to push.")
      }
    }
    lines += transfer.warnings.map { "warning: \($0.message)".yellow }
    lines += syncFindingsLines(transfer.findings, dryRun: transfer.dryRun)
    return lines.isEmpty ? "Nothing to do." : lines.joined(separator: "\n")
  }

  static func syncAbortText(_ abort: SyncAbortPayload) -> String {
    guard abort.aborted else { return "No merge is in progress: there is nothing to undo." }
    let verb = abort.dryRun ? "Would undo" : "Undid"
    var lines = ["\(verb) the merge."]
    if !abort.discardedPaths.isEmpty {
      lines.append(abort.dryRun ? "It would discard the merge result of:" : "Discarded the merge result of:")
      lines += abort.discardedPaths.map { "  \($0)" }
    }
    return lines.joined(separator: "\n")
  }

  static func syncConflictText(_ details: SyncConflictDetails) -> String {
    var lines = ["Conflicts:"]
    lines += details.paths.map { "  \($0.path)  \($0.kind.rawValue.replacing("_", with: " "))" }
    lines.append("")
    lines.append("Prompt for a coding agent:")
    lines.append(details.resolvePrompt)
    return lines.joined(separator: "\n")
  }

  private static func plural(_ count: Int, _ noun: String) -> String {
    "\(count) \(noun)\(count == 1 ? "" : "s")"
  }

  private static func syncFindingsLines(_ findings: [SyncFinding], dryRun: Bool) -> [String] {
    var lines: [String] = []
    let blocking = findings.filter(\.blocks)
    if !blocking.isEmpty {
      lines.append(
        (dryRun
          ? "Findings that stop a real run (pass --allow-findings after you check them):"
          : "Allowed findings:").yellow)
      lines += blocking.map { "  \(syncFindingText($0))" }
    }
    lines += findings.filter { !$0.blocks }.map { "note: \(syncFindingText($0))".dim }
    return lines
  }

  static func syncFindingText(_ finding: SyncFinding) -> String {
    let place = finding.path + (finding.line.map { ":\($0)" } ?? "")
    let commit = finding.commit.map { " in \($0.prefix(9))" } ?? ""
    return "\(place)\(commit)  \(finding.kind.rawValue.replacing("_", with: " "))  \(finding.preview)"
  }
}
