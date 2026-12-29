import AppKit
import ComposableArchitecture
import SwiftUI

enum ActiveAgentRowPresentation {
  static func subtitle(
    for entry: ActiveAgentEntry,
    branchName: String,
    showTabTitles: Bool,
    workflowBadge: String? = nil
  ) -> String {
    workflowBadge ?? (showTabTitles ? paneTitle(for: entry) : branchName)
  }

  static func helpText(
    for entry: ActiveAgentEntry,
    branchName: String,
    showTabTitles: Bool,
    showAgentName: Bool = true,
    wait: String? = nil
  ) -> String {
    [
      showAgentName ? nil : entry.displayName,
      showTabTitles ? branchName : paneTitle(for: entry),
      stateHelpText(for: entry, wait: wait),
    ]
    .compactMap(\.self)
    .joined(separator: "\n")
  }

  /// The row's icon is hidden from accessibility, so a hidden name must still be spoken here.
  static func repositoryAccessibilityLabel(
    for entry: ActiveAgentEntry,
    repositoryName: String,
    showAgentName: Bool
  ) -> String {
    showAgentName ? repositoryName : "\(entry.displayName), \(repositoryName)"
  }

  /// The label of a subtitle that moved up to the title line (docs-ai 092): the hidden agent
  /// name, then the subtitle as the row shows it, with a remote agent's host.
  static func promotedTitleAccessibilityLabel(for entry: ActiveAgentEntry, subtitle: String) -> String {
    let shownSubtitle =
      entry.remote.map { "\(RemoteAgentPresentation.hostLabel(for: $0)) \u{00B7} \(subtitle)" } ?? subtitle
    return "\(entry.displayName), \(shownSubtitle)"
  }

  /// Why the state of the row is as it is. The island roster, whose subtitle already shows title and branch, uses it
  /// alone.
  static func stateHelpText(for entry: ActiveAgentEntry, wait: String?) -> String? {
    let lines = [remoteHelpText(for: entry), AgentWaitStatus(entry.displayState, wait: wait)?.reason]
      .compactMap(\.self)
    return lines.isEmpty ? nil : lines.joined(separator: "\n")
  }

  /// The reason a remote agent's observation rests on what it does; nil for a local agent.
  static func remoteHelpText(for entry: ActiveAgentEntry) -> String? {
    entry.remote.map(RemoteAgentPresentation.explanation)
  }

  /// The island roster has room for both, so it shows "pane title · branch" regardless of the
  /// sidebar's either/or setting. A live Workflow badge still takes the whole line.
  static func combinedSubtitle(
    for entry: ActiveAgentEntry,
    branchName: String,
    workflowBadge: String? = nil
  ) -> String {
    if let workflowBadge { return workflowBadge }
    let title = paneTitle(for: entry)
    return title == branchName ? title : "\(title) \u{00B7} \(branchName)"
  }

  static func paneTitle(for entry: ActiveAgentEntry) -> String {
    let trimmed = entry.paneTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? String(localized: "Untitled tab") : trimmed
  }
}

struct ActiveAgentRowContextMenu: View {
  @Dependency(FeatureFlags.self) private var featureFlags
  let entry: ActiveAgentEntry
  let directory: URL?
  let send: (ActiveAgentsFeature.Action) -> Void

  @Dependency(WorkflowStartClient.self) private var workflowStartClient

  var body: some View {

    if featureFlags.workflowUI {
      runWorkflowMenu
    }

    Button("Mark as Read") {
      send(.markAsReadTapped(entry.id))
    }
    .help("Clear this agent's unread notifications without switching to it")

    // A remote agent's directory is on its host; the local path is the `ssh`'s.
    if let directory, entry.remote == nil {
      Divider()
      Button("Copy Path") {
        copyToClipboard(directory.path)
      }
      .help("Copy the agent's working directory path")
      Button("Reveal in Finder") {
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: directory.path)
      }
      .help("Reveal the agent's working directory in Finder")
    }

    if let session = entry.session {
      Divider()
      Button("Copy Session ID") {
        copyToClipboard(session.id)
      }
      .help("Copy this agent's native session ID")

      if let transcriptPath = session.transcriptPath {
        Button("Copy Session Path") {
          copyToClipboard(transcriptPath.path)
        }
        .help("Copy the on-disk path of this agent's session log")
        Button("Reveal Session in Finder") {
          NSWorkspace.shared.selectFile(
            transcriptPath.path,
            inFileViewerRootedAtPath: transcriptPath.deletingLastPathComponent().path
          )
        }
        .help("Select this agent's session log in Finder")
      }
    }
  }

  private func copyToClipboard(_ text: String) {
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
  }

  /// The catalog is read when the menu opens, so file edits show without a relaunch.
  @ViewBuilder
  private var runWorkflowMenu: some View {
    let workflows = workflowStartClient.catalog(entry.worktreeID).filter(\.isRunnable)
    if !workflows.isEmpty {
      Menu("Run Workflow") {
        ForEach(workflows) { item in
          Button(item.name) {
            send(.runWorkflowTapped(entry.id, workflowKey: item.key))
          }
          .help(item.workflowDescription ?? String(localized: "Run \(item.name) from this agent's pane"))
        }
      }
    }
  }
}
