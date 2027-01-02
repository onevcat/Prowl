// ProwlCLI/Output/OutputRenderer.swift
// Renders command responses for terminal output.

import Foundation
import ProwlCLIShared
import Rainbow

enum OutputRenderer {
  static func render(_ response: CommandResponse, mode: OutputMode) {
    switch mode {
    case .json:
      renderJSON(response)
    case .text:
      renderText(response)
    }
  }

  static func renderError(
    code: String, message: String, command: String, mode: OutputMode, details: RawJSON? = nil
  ) {
    let schemaVersion = "prowl.cli.\(command).v1"
    let response = CommandResponse(
      ok: false,
      command: command,
      schemaVersion: schemaVersion,
      error: CommandError(code: code, message: message, details: details)
    )
    render(response, mode: mode)
  }

  // MARK: - JSON

  private static func renderJSON(_ response: CommandResponse) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? encoder.encode(response),
       let jsonString = String(data: data, encoding: .utf8)
    {
      print(jsonString)
    }
  }

  // MARK: - Text

  private static func renderText(_ response: CommandResponse) {
    if response.ok {
      if response.command == "list",
         let data = response.data,
         let payload = try? data.decode(as: ListCommandPayload.self)
      {
        print(renderList(payload))
        return
      }

      if response.command == "send",
         let data = response.data,
         let payload = try? data.decode(as: SendCommandPayload.self)
      {
        print(renderSend(payload))
        return
      }

      if response.command == "agents",
         let data = response.data,
         let payload = try? data.decode(as: AgentsCommandPayload.self)
      {
        print(renderAgents(payload))
        return
      }

      if response.command == "agents.resume",
         let data = response.data,
         let payload = try? data.decode(as: AgentsResumePayload.self)
      {
        print(resumeText(payload))
        return
      }

      if response.command == "agents.read",
         let data = response.data,
         let payload = try? data.decode(as: AgentReadCommandPayload.self)
      {
        renderAgentsRead(payload)
        return
      }

      if response.command == "agents.signal",
         let data = response.data,
         let payload = try? data.decode(as: AgentSignalCommandPayload.self)
      {
        print(agentSignalText(payload))
        for line in agentSignalWarningLines(payload) {
          FileHandle.standardError.write(Data((line + "\n").utf8))
        }
        return
      }

      if response.command == "agents.dispatch",
         let data = response.data,
         let payload = try? data.decode(as: AgentDispatchCommandPayload.self)
      {
        print(dispatchText(payload))
        return
      }

      if ["task.read", "task.accept", "task.return", "task.cancel", "task.move", "task.gate"].contains(response.command), let data = response.data,
        let task = try? data.decode(as: TaskReadPayload.self)
      {
        print(taskReadText(task))
        return
      }

      if ["agents.dispatch-complete", "task.done", "task.fail"].contains(response.command),
         let data = response.data,
         let payload = try? data.decode(as: DispatchCompleteCommandPayload.self)
      {
        print(dispatchCompleteText(payload))
        return
      }

      if response.command == "agents.dispatch-abandon",
         let data = response.data,
         let payload = try? data.decode(as: DispatchAbandonCommandPayload.self)
      {
        print(dispatchAbandonText(payload))
        return
      }

      if response.command == "inbox", let data = response.data,
         let payload = try? data.decode(as: InboxListPayload.self)
      {
        print(inboxText(payload))
        return
      }
      if response.command == "inbox.read", let data = response.data,
         let payload = try? data.decode(as: InboxReadPayload.self)
      {
        print(inboxReadText(payload))
        return
      }
      if response.command == "events.export", let data = response.data,
         let payload = try? data.decode(as: EventsExportPayload.self)
      {
        print(eventsText(payload))
        return
      }
      if response.command == "mission.status", let data = response.data,
         let payload = try? data.decode(as: MissionStatusPayload.self)
      {
        print(missionStatusText(payload))
        return
      }
      if response.command == "mission.start", let data = response.data,
        let payload = try? data.decode(as: MissionStartPayload.self)
      {
        print(missionStartText(payload))
        return
      }
      if response.command == "mission.assign", let data = response.data,
        let payload = try? data.decode(as: MissionAssignPayload.self)
      {
        print(missionAssignText(payload))
        return
      }
      if response.command == "mission.dismiss", let data = response.data,
        let payload = try? data.decode(as: MissionDismissPayload.self)
      {
        print(missionDismissText(payload))
        return
      }
      if response.command == "mission.report", let data = response.data,
        let payload = try? data.decode(as: MissionReportPayload.self)
      {
        print(missionReportText(payload))
        return
      }
      if response.command == "mission.report", let data = response.data,
        let payload = try? data.decode(as: MissionMessagePayload.self)
      {
        print(missionMessageText(payload))
        return
      }
      if response.command == "mission.card", let data = response.data,
        let payload = try? data.decode(as: MissionCardPayload.self)
      {
        print(readableText(payload.text))
        return
      }
      if response.command == "mission.close", let data = response.data,
        let payload = try? data.decode(as: MissionClosePayload.self)
      {
        print(missionCloseText(payload))
        return
      }
      if response.command == "mission.reopen", let data = response.data,
        let payload = try? data.decode(as: MissionReopenPayload.self)
      {
        print(missionReopenText(payload))
        return
      }
      if response.command == "mission.resume", let data = response.data,
        let payload = try? data.decode(as: MissionResumePayload.self)
      {
        print(missionResumeText(payload))
        return
      }
      if response.command == "mission.timeline", let data = response.data,
        let payload = try? data.decode(as: MissionTimelinePayload.self)
      {
        print(timelineText(payload))
        return
      }
      if response.command == "mission.log", let data = response.data,
         let payload = try? data.decode(as: MissionLogPayload.self)
      {
        print(missionLogText(payload))
        return
      }
      if ["message", "mission.reply"].contains(response.command), let receipt = try? response.data?.decode(as: QuestionReceipt.self) {
        print(questionText(receipt))
        return
      }
      if response.command == "message",
         let data = response.data,
         let payload = try? data.decode(as: MessageCommandPayload.self)
      {
        print(messageText(payload))
        return
      }

      if response.command == "agents.wait",
         let data = response.data,
         let payload = try? data.decode(as: AgentWaitCommandPayload.self)
      {
        print(agentWaitText(payload))
        return
      }

      if response.command == "profiles",
         let data = response.data,
         let payload = try? data.decode(as: ProfilesCommandPayload.self)
      {
        print(renderProfiles(payload))
        return
      }

      if response.command == "profiles.runtimes",
         let data = response.data,
         let payload = try? data.decode(as: ProfilesRuntimesCommandPayload.self)
      {
        print(renderProfileRuntimes(payload))
        return
      }

      if response.command == "profiles.add" || response.command == "profiles.update",
         let data = response.data,
         let payload = try? data.decode(as: ProfilesWriteCommandPayload.self)
      {
        print(renderProfileWrite(payload, command: response.command))
        return
      }

      if response.command == "projects.suggest",
         let data = response.data,
         let payload = try? data.decode(as: ProjectsSuggestCommandPayload.self)
      {
        print(renderProjectSuggestions(payload))
        return
      }

      if response.command == "projects.resolve" || response.command == "projects.add",
         let data = response.data,
         let payload = try? data.decode(as: ProjectsCommandProject.self)
      {
        print(renderProject(payload, command: response.command))
        return
      }

      if response.command == "folders.list",
         let data = response.data,
         let payload = try? data.decode(as: FoldersListCommandPayload.self)
      {
        print(renderFolders(payload))
        return
      }

      if response.command == "worktree.create",
         let data = response.data,
         let payload = try? data.decode(as: WorktreeCreateCommandPayload.self)
      {
        print(renderWorktreeCreate(payload))
        for line in worktreeWarningLines(payload.warnings) {
          FileHandle.standardError.write(Data((line + "\n").utf8))
        }
        return
      }

      if response.command == "worktree.archive",
         let data = response.data,
         let payload = try? data.decode(as: WorktreeArchiveCommandPayload.self)
      {
        print(renderWorktreeArchive(payload))
        for line in worktreeWarningLines(payload.warnings) {
          FileHandle.standardError.write(Data((line + "\n").utf8))
        }
        return
      }

      if response.command == "worktree.list",
         let data = response.data,
         let payload = try? data.decode(as: WorktreeListCommandPayload.self)
      {
        print(renderWorktreeList(payload))
        return
      }

      if response.command == "canvas",
         let data = response.data,
         let payload = try? data.decode(as: CanvasCommandPayload.self)
      {
        print(renderCanvas(payload))
        return
      }

      if response.command == "skills",
         let data = response.data,
         let payload = try? data.decode(as: SkillsCommandPayload.self)
      {
        renderSkills(payload)
        return
      }

      if response.command == "sync",
         let data = response.data,
         let payload = try? data.decode(as: SyncCommandPayload.self)
      {
        print(syncText(payload))
        return
      }

      if response.command == "workflow",
         let data = response.data,
         let payload = try? data.decode(as: WorkflowCommandPayload.self)
      {
        renderWorkflow(payload)
        return
      }

      if response.command == "focus",
         let data = response.data,
         let payload = try? data.decode(as: FocusCommandPayload.self)
      {
        print(renderFocus(payload))
        return
      }

      if response.command == "key",
         let data = response.data,
         let payload = try? data.decode(as: KeyCommandPayload.self)
      {
        print(renderKey(payload))
        return
      }

      if response.command == "read",
         let data = response.data,
         let payload = try? data.decode(as: ReadCommandPayload.self)
      {
        print(renderRead(payload))
        return
      }

      if response.command == "create" || response.command == "close",
         let data = response.data,
         let payload = try? data.decode(as: LifecycleCommandPayload.self)
      {
        print(renderLifecycle(payload, command: response.command))
        renderLifecycleWarnings(payload)
        return
      }

      if response.command == "tab",
         let data = response.data,
         let payload = try? data.decode(as: TabCommandPayload.self)
      {
        print(renderTab(payload))
        return
      }

      if response.command == "pane",
         let data = response.data,
         let payload = try? data.decode(as: PaneCommandPayload.self)
      {
        print(renderPane(payload))
        return
      }

      if response.command == "open" {
        return
      }

      print("ok: \(response.command)")
      return
    }

    if let error = response.error {
      FileHandle.standardError.write(
        Data("\(errorText(error, command: response.command))\n".utf8)
      )
    }
  }

  private static func renderList(_ payload: ListCommandPayload) -> String {
    guard !payload.items.isEmpty else {
      return "No panes found."
    }

    // Group items by worktree, preserving order of first appearance.
    var worktreeOrder: [String] = []
    var worktreeGroups: [String: [ListCommandItem]] = [:]
    for item in payload.items {
      let key = item.worktree.id
      if worktreeGroups[key] == nil {
        worktreeOrder.append(key)
      }
      worktreeGroups[key, default: []].append(item)
    }

    var lines: [String] = []

    for (index, worktreeID) in worktreeOrder.enumerated() {
      guard let items = worktreeGroups[worktreeID], let first = items.first else { continue }

      if index > 0 {
        lines.append("")
      }

      // Worktree header: "ProjectName:branch (status)"
      let projectName = projectName(from: first.worktree.path)
      let statusText: String
      switch first.task.status {
      case .running:
        statusText = "running".green
      case .idle:
        statusText = "idle".dim
      case nil:
        statusText = "n/a".dim
      }
      lines.append(
        "\(projectName.cyan.bold)\(":".dim)\(first.worktree.name) (\(statusText))  \(first.worktree.id.dim)"
      )
      lines.append("  \("path:".dim) \(first.worktree.displayPath)")

      // Group panes by tab within this worktree.
      var tabOrder: [String] = []
      var tabGroups: [String: [ListCommandItem]] = [:]
      for item in items {
        let tabKey = item.tab.id
        if tabGroups[tabKey] == nil {
          tabOrder.append(tabKey)
        }
        tabGroups[tabKey, default: []].append(item)
      }

      let worktreePath = normalizeTrailingSlash(first.worktree.path)

      for (tabIndex, tabID) in tabOrder.enumerated() {
        guard let tabItems = tabGroups[tabID], let firstTab = tabItems.first else { continue }

        let tabNum = "Tab \(tabIndex + 1):"
        let tabHandle = firstTab.tab.handle.map { "t\($0)" } ?? firstTab.tab.id
        let selectedMark = firstTab.tab.selected ? "*".yellow : " "
        let tabTitle = firstTab.tab.selected ? firstTab.tab.title.yellow : firstTab.tab.title
        lines.append("  [\(selectedMark)] \(tabNum.dim) \(tabTitle)  \(tabHandle.dim)")

        for (paneIndex, item) in tabItems.enumerated() {
          let focusMark = item.pane.focused ? ">".green.bold : " "
          let paneNum = item.pane.focused ? "Pane \(paneIndex + 1):".green : "Pane \(paneIndex + 1):".dim
          let paneTitle = item.pane.focused ? item.pane.title.green.bold : item.pane.title.dim

          var paneLine = "      \(focusMark) \(paneNum) \(paneTitle)"

          // Show the detected coding agent (claude/codex/…) when present.
          if let agent = item.pane.agent, !agent.isEmpty {
            paneLine += "  \("⟦\(agent)⟧".dim)"
          }

          // Only show cwd when it differs from the worktree path.
          if let cwd = item.pane.cwd, normalizeTrailingSlash(cwd) != worktreePath {
            paneLine += "  \(cwd.dim)"
          }

          let paneHandle = item.pane.handle.map { "p\($0)" } ?? item.pane.id
          paneLine += "  \(paneHandle.dim)"
          lines.append(paneLine)
        }
      }
    }

    return lines.joined(separator: "\n")
  }

  static func renderAgents(_ payload: AgentsCommandPayload) -> String {
    let order: [AgentsCommandStatus: Int] = [
      .blocked: 0,
      .working: 1,
      .done: 2,
      .idle: 3,
    ]
    let indexedAgents = payload.agents.enumerated()
    let sortedAgents = indexedAgents.sorted { left, right in
      let leftRank = order[left.element.status] ?? Int.max
      let rightRank = order[right.element.status] ?? Int.max
      if leftRank != rightRank {
        return leftRank < rightRank
      }
      return left.offset < right.offset
    }.map(\.element)

    var lines = sortedAgents.map { agent in
      let statusLabel = agentStatusLabel(agent.status)
      let projectLabel = "\(agent.project.name):\(agent.project.branch)"
      let paneHandle = agent.pane.handle.map { "p\($0)" } ?? agent.pane.id
      let sessionLabel = agent.session.map { "  session=\($0.id) [\($0.confidence)]" } ?? ""
      let recordLabel = agent.agentID.map { "  agent=\($0)" } ?? ""
      return "\(statusLabel)  \(agent.name)  \(projectLabel)  \(agent.tab.title)  \(paneHandle)\(sessionLabel)"
        + recordLabel + (agent.remote.map(remoteLabel) ?? "")
    }
    for agent in payload.suspended ?? [] {
      let profile = agent.profile.name ?? "\(agent.profile.id) (deleted)"
      lines.append(
        "Suspended  \(profile)  \(agent.runtime)  \(agent.worktree.branch)  pid=\(agent.pid)"
          + taskCounts(agent.tasks) + "  agent=\(agent.agentID)")
      lines.append(
        "  End the process before running prowl agents resume \(agent.agentID)."
          + " fg will not restore the agent identity.")
    }
    return lines.isEmpty ? "No agents found." : lines.joined(separator: "\n")
  }

  private static func taskCounts(_ counts: AgentTaskCounts) -> String {
    "  tasks: \(counts.given) given, \(counts.held) held"
  }

  /// `prowl agents resume`: the record and the pane that hosts its agent now.
  static func resumeText(_ payload: AgentsResumePayload) -> String {
    var lines = [
      "Resumed agent \(payload.agentID) in \(resumePaneLabel(payload.pane))",
      "  runtime: \(payload.runtime)  session=\(payload.sessionID)",
      "  profile: \(payload.profile.name) (\(payload.profile.settings) settings)",
    ]
    if let ids = payload.dispatchIDs, !ids.isEmpty {
      lines.append("  resumed dispatches: " + ids.joined(separator: ", "))
    }
    return lines.joined(separator: "\n")
  }

  static func resumePaneLabel(_ pane: AgentsResumePane) -> String {
    pane.handle.map { "p\($0) (\(pane.id))" } ?? pane.id
  }

  /// `  remote=alice@box [stale]`: the host plus every qualifier that makes the state weaker
  /// than a fresh probed observation.
  static func remoteLabel(_ remote: AgentsCommandRemote) -> String {
    var qualifiers: [String] = []
    if remote.confidence != "probed" { qualifiers.append(remote.confidence) }
    if remote.freshness != "fresh" { qualifiers.append(remote.freshness) }
    if !remote.stateKnown { qualifiers.append("state unknown") }
    if remote.correlation != "correlated" { qualifiers.append(remote.correlation) }
    let suffix = qualifiers.isEmpty ? "" : " [\(qualifiers.joined(separator: ", "))]"
    return "  remote=\(remote.host ?? "unresolved")\(suffix)"
  }

  static func agentSignalWarningLines(_ payload: AgentSignalCommandPayload) -> [String] {
    (payload.warnings ?? []).map { "warning: [\($0.code.rawValue)] \($0.message)" }
  }

  static func agentSignalText(_ payload: AgentSignalCommandPayload) -> String {
    let event: String
    if payload.signal.event == .progress, let progress = payload.signal.progress {
      event = "progress=\(progress)"
    } else {
      event = payload.signal.event.rawValue
    }
    return "Signaled \(event) for pane \(payload.pane.id)."
  }

  static func taskReadText(_ task: TaskReadPayload) -> String {
    let warning = task.state == .pending || task.viewer == .giver ? "" : " Do not start this task."
    var lines = [
      "Task \(task.id) (\(task.state.rawValue)), assignment \(task.assignment), from \(task.giver)\(note(task.giverAgent, after: task.giver))\(warning)"
    ]
    if let held = task.stillHeld, let assignment = held.assignment {
      let command =
        held.brief == true
        ? "prowl mission report --kind result --summary <file>"
        : "prowl task done \(held.id) --assignment \(assignment) --summary \"<result>\""
      lines.append("You still hold task \(held.id), which this task serves. When it is complete, run \(command)")
    }
    if let gate = task.gate { lines.append(gate.description) }
    if task.awaitingDecision == true {
      if task.viewer == .giver {
        lines.append(
          "Awaiting your decision." + (task.outcome == .failed ? " A failed submission cannot be accepted." : ""))
      } else if task.viewer == .holder {
        lines.append("Awaiting the giver's decision.")
      }
    } else if task.viewer == .giver, task.decision == nil, task.state == .interrupted || task.state == .gone {
      lines.append("Inspect existing work before recovery, task move or task cancel.")
    }
    if let n = task.submission {
      lines.append(
        "HEAD: \(task.facts?.head ?? "unknown"), uncommitted files: "
          + (task.facts?.changedFiles.map(String.init) ?? "unknown"))
      if task.brief == true, let facts = task.facts {
        lines += facts.committedWork(worktree: task.target.worktree.path)
      }
      if let working = task.facts?.working, !working.isEmpty {
        lines.append("Members that worked at the submission: \(working.joined(separator: ", "))")
      }
      if let open = task.facts?.openWork {
        lines.append("Forced with open work: \(open.map(\.text).joined(separator: "; "))")
      }
      lines.append("Submission \(n) (\(task.outcome?.rawValue ?? "unknown")): \(task.summary ?? "")")
    }
    if let parent = task.serves { lines.append("Serves: \(parent)") }
    if let status = task.status { lines.append("Pointer: \(status.rawValue) to \(task.target.pane.id)") }
    if let reason = task.queueReason { lines.append(queueReasonText(reason)) }
    if let decision = task.decision { lines.append("Decision: \(decision.rawValue)") }
    if task.replayed == true { lines.append("Replayed") }
    if let question = task.question {
      lines.append("The return limit is reached. The party above you decides. The task did not change.")
      lines.append(questionText(question))
    }
    if let reason = task.reason { lines.append("Return reason: \(reason)") }
    lines.append(task.prompt)
    return readableText(lines.joined(separator: "\n"))
  }

  static func dispatchText(_ payload: AgentDispatchCommandPayload) -> String {
    var lines = [
      "Dispatched \(payload.dispatch.id) (\(payload.dispatch.state.rawValue))",
      "  pane: \(payload.target.pane.id)",
      "  created: \(payload.dispatch.createdAt)",
    ]
    if let status = payload.status, let assignment = payload.assignment {
      lines.append("  delivery: \(status.rawValue), assignment: \(assignment)")
    }
    if let reason = payload.queueReason { lines.append(queueReasonText(reason)) }
    if let replaced = payload.replacedDraft {
      lines.append(
        replaced.cleared
          ? "  replaced draft: \(draftExcerpt(replaced.text))" + recoveryNote(replaced.recovery)
          : "  draft not cleared, sent anyway: \(draftExcerpt(replaced.text))")
    }
    return lines.joined(separator: "\n")
  }

  /// The start of a draft on one line, so a refusal or receipt shows what was in the way.
  static func draftExcerpt(_ text: String) -> String {
    let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    let excerpt = collapsed.count > 60 ? collapsed.prefix(60) + "…" : collapsed[...]
    return "“\(excerpt)”"
  }

  static func recoveryNote(_ recovery: AgentDraftRecovery?) -> String {
    switch recovery {
    case .stash:
      " (stashed; the agent puts it back in the input box after the message)"
    case nil: " (cleared)"
    }
  }

  static func dispatchCompleteText(_ payload: DispatchCompleteCommandPayload) -> String {
    let replayed = payload.replayed ? " (replayed)" : ""
    let version = payload.submission.map { ", submission \($0)" } ?? ""
    return [
      "Completed dispatch \(payload.receipt.id): \(payload.receipt.outcome.rawValue)\(version)\(replayed)",
      "  pane: \(payload.target.pane.id)",
      "  summary: \(payload.receipt.summary)",
    ].joined(separator: "\n")
  }

  static func dispatchAbandonText(_ payload: DispatchAbandonCommandPayload) -> String {
    let replayed = payload.replayed ? " (replayed)" : ""
    return [
      "Abandoned dispatch \(payload.record.id)\(replayed)",
      "  pane: \(payload.target.pane.id)",
      "  reason: \(payload.record.reason)",
    ].joined(separator: "\n")
  }

  /// The text may come from another pane. Leave line feeds and tabs readable without
  /// letting other control characters act on the reader's terminal.
  private static func readableText(_ text: String) -> String {
    var result = ""
    for scalar in text.unicodeScalars {
      if scalar.properties.generalCategory == .control && scalar != "\n" && scalar != "\t" {
        result += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
      } else {
        result.unicodeScalars.append(scalar)
      }
    }
    return result
  }

  static func questionText(_ receipt: QuestionReceipt) -> String {
    var text = "Question \(receipt.id) (\(receipt.state.rawValue))"
    switch receipt.state {
    case .open:
      if let parent = receipt.parentID { text += "\nYou still owe the answer to \(parent)." }
      text += "\nEnd your turn if you have nothing else to do. A reply or no answer will wake you."
    case .withdrawn, .noAnswer:
      if receipt.sentAsMessage == true { text += "\nYour reply was stored as a plain message. The question stays closed." }
    case .answered:
      break
    }
    return readableText(text)
  }

  /// The name and the IDs of the agent that the field does not have, always in this order.
  private static func note(_ agent: AgentIdentity?, after field: String) -> String {
    func missing(_ kind: String, _ id: String?) -> String? {
      id.flatMap { field.contains($0) ? nil : "\(kind) \($0)" }
    }
    let parts = [agent?.name, missing("agent", agent?.agentID), missing("pane", agent?.paneID)].compactMap(\.self)
    return parts.isEmpty ? "" : " (\(parts.joined(separator: ", ")))"
  }

  static func inboxText(_ payload: InboxListPayload) -> String {
    if payload.items.isEmpty { return "No unread items." }
    return payload.items.map { item in
      let note = item.historical == true ? " (historical)" : ""
      return readableText("\(item.id)  \(item.kind.rawValue) from \(item.sender) (\(item.state.rawValue))\(note)")
    }.joined(separator: "\n")
  }

  static func inboxReadText(_ payload: InboxReadPayload) -> String {
    let item = payload.item
    var lines = ["\(item.id)  \(item.kind.rawValue) from \(item.sender)"]
    if let task = item.task {
      let version = task.submission.map { ", submission \($0)" } ?? ""
      lines.append("Task \(task.id), assignment \(task.assignment)\(version)")
    }
    if let question = item.question {
      lines.append("Question \(question.id) (\(question.state.rawValue))")
      if let parent = question.parentID, item.kind == .reply || item.kind == .noAnswer {
        lines.append("Check the original question with prowl inbox read \(parent) before replying.")
      }
      if item.kind == .question || item.kind == .reminder, question.state == .withdrawn {
        lines.append("No reply needed. The original text below is historical.")
      }
      if item.kind == .question || item.kind == .reminder, question.state == .open {
        if item.questionKind == nil {
          lines.append("Reply with prowl message --reply \(question.id) --text -")
        } else if item.questionKind != .returnLimit {
          lines.append(
            "Reply with prowl mission reply \(question.id) --text -, "
              + "or pass it up with prowl message --forward \(question.id)")
        }
      }
    }
    if item.kind == .missionClosed, let mission = item.missionID {
      lines.append("The person closed the Mission \(mission). Its open work is cancelled.")
    }
    if item.kind == .missionReassigned, item.historical != true, let mission = item.missionID {
      lines.append(
        "While you were gone, the person made a different agent the parent of the Mission \(mission). Do not give it "
          + "work, answer its lead or decide about its results: all that waited for you is with the new parent. "
          + "You do not have to do anything.")
    }
    if item.kind == .resultVoid {
      lines.append("The Mission got new work after this result. It needs no decision. A new result follows.")
    }
    lines.append(payload.body)
    return readableText(lines.joined(separator: "\n"))
  }

  static func eventsText(_ payload: EventsExportPayload) -> String {
    var lines = payload.events.map { "\($0.sequence)  \($0.time)  \($0.kind)  \($0.recordID)  \($0.actor)" }
    if lines.isEmpty { lines = ["No events."] }
    if let commands = payload.commands { lines.append("Recorded commands: \(commands.count) (use --json)") }
    if let next = payload.next { lines.append("More events: use --after \(next)") }
    return lines.joined(separator: "\n")
  }

  static func missionStatusText(_ payload: MissionStatusPayload) -> String {
    if payload.missions.isEmpty { return "No open Missions." }
    return payload.missions.map { mission in
      var lines = [
        "\(mission.id)  \(mission.name) (\(mission.state.rawValue))",
      ]
      if let summary = mission.summary {
        let state = summary.state.rawValue.replacingOccurrences(of: "_", with: " ")
        lines.append("  \(state)\(summary.seen == false ? " (not seen)" : ""): \(summary.reason)")
        if let reason = summary.mergeCloseReason { lines.append("  \(reason)") }
        // The line about a parent that is gone has the same command.
        if mission.state == .interrupted, summary.state == .problem, mission.parent.gone != true {
          lines.append("  To bring back its sessions: prowl mission resume \(mission.id)")
        }
      }
      lines += mission.needsYou.map { need in
        "  waits for the person: \(need.kind.rawValue.replacingOccurrences(of: "_", with: " ")) \(need.id)"
          + (need.member.map { " from \($0)" } ?? "") + ", since \(need.time)"
          + (need.kind == .result ? ". The person decides in the app, or tells the lead in its pane" : "")
      }
      lines += [
        "  worktree: \(mission.worktree.path) (started on \(mission.worktree.branch))",
        "  parent: \(mission.parent.agentID.map { "agent " + $0 + note(mission.parent.identity, after: $0) } ?? "person")",
      ]
      if let pause = mission.pause, mission.summary?.reason.hasPrefix(pause.reason) != true {
        lines.append("  \(pause.reason)")
      }
      if mission.parent.gone == true, mission.state != .closed {
        lines.append("  " + goneParentText(mission.id))
      }
      lines.append("  seats: \(mission.seats.map { seat in seat.name + (seat.gate.map { " (gate: \($0))" } ?? "") }.joined(separator: ", "))")
      lines += mission.members.map { member in
        "  \(member.name): \(member.state.rawValue)" + (member.agentID.map { ", agent " + $0 } ?? "")
          + (member.paneID.map { ", pane " + $0 } ?? "")
      }
      lines += mission.workflowPanes.map { pane in
        "  workflow role \(pane.role): \(pane.state.rawValue)" + (pane.paneID.map { ", pane " + $0 } ?? "")
          + ", run \(pane.runID)" + (pane.member.map { ", started by \($0)" } ?? "")
      }
      lines += mission.tasks.map { task in
        "  \(task.brief ? "brief" : "task") \(task.id): \(task.decision?.rawValue ?? task.state.rawValue)"
          + (task.member.map { ", \($0)" } ?? "") + ", assignment \(task.assignment)"
          + (task.submission.map { ", submission \($0)" } ?? "")
          + (task.gate.map { "\n    " + $0.description } ?? "")
          + (task.acceptance.map { "\n    " + $0.description } ?? "")
          + (task.resuming == true ? " (the member starts again and continues it, do not give it again)" : "")
      }
      if let progress = mission.progress { lines.append("  progress (\(progress.time)): \(progress.text)") }
      return readableText(lines.joined(separator: "\n"))
    }.joined(separator: "\n\n")
  }

  static func missionStartText(_ payload: MissionStartPayload) -> String {
    var lines = [
      "Started the Mission.", missionStatusText(.init(missions: [payload.mission])),
      payload.brief.map { brief in
        "The lead has the brief \(brief). "
          // The person has no inbox.
          + (payload.mission.parent.kind == .person
            ? "Read its result with: prowl task read \(brief)" : "Its result comes to your inbox.")
      } ?? "The lead waits for you. Type into its pane.",
    ]
    lines += payload.warnings.map { "Warning: \($0.message)" }
    return readableText(lines.joined(separator: "\n"))
  }

  static func missionAssignText(_ payload: MissionAssignPayload) -> String {
    let task = payload.task.map { " task \($0)" }
    var lines: [String]
    switch payload.session {
    case .new: lines = ["\(payload.member) has a new session" + (task.map { " with" + $0 } ?? "")]
    case .resumed: lines = ["Resumed \(payload.member)" + (task.map { " and gave it" + $0 } ?? "")]
    case nil: lines = [(payload.started ? "Started \(payload.member) with" : "Gave \(payload.member)") + (task ?? "")]
    }
    if let status = payload.status { lines.append("  status: \(status.rawValue)") }
    lines.append("  pane: \(payload.target.pane.id)")
    if !payload.continued.isEmpty { lines.append("  open tasks: \(payload.continued.joined(separator: ", "))") }
    if let reason = payload.queueReason { lines.append(queueReasonText(reason)) }
    lines += payload.warnings.map { "Warning: \($0.message)" }
    return readableText(lines.joined(separator: "\n"))
  }

  static func missionDismissText(_ payload: MissionDismissPayload) -> String {
    var lines = [payload.replayed ? "\(payload.member) was dismissed before." : "Dismissed \(payload.member)."]
    if !payload.cancelled.isEmpty { lines.append("  cancelled tasks: \(payload.cancelled.joined(separator: ", "))") }
    if !payload.unanswered.isEmpty {
      lines.append("  questions with no answer: \(payload.unanswered.joined(separator: ", "))")
    }
    lines += payload.warnings.map { "Warning: \($0.message)" }
    return readableText(lines.joined(separator: "\n"))
  }

  static func missionReportText(_ payload: MissionReportPayload) -> String {
    let isForPerson = payload.personDecides == true
    var lines = [
      "\(payload.replayed ? "Already sent" : "Sent") the result as submission \(payload.submission) of the brief "
        + "\(payload.task) (assignment \(payload.assignment)). "
        + (isForPerson
          ? "The person decides. Tell them that the result is ready and that they can answer here. Then end your turn."
          : "Your parent decides. End your turn.")
    ]
    if !isForPerson, !payload.replayed {
      lines.append(
        "When the person accepts the result here, tell them that it is not accepted yet, and that they can tell your "
          + "parent.")
    }
    if isForPerson {
      let version = "\(payload.task) --assignment \(payload.assignment) --submission \(payload.submission)"
      if payload.outcome == .succeeded {
        lines.append("When they clearly accept it: prowl task accept \(version) --from-person")
      }
      lines += [
        "When they want changes, first pipe their words to: prowl task return \(version) --reason - --from-person",
        "Then do the work and send a new result.",
        "When their answer is not clear, ask them. Do not guess.",
      ]
    }
    if let open = payload.openWork {
      lines.append("It lists this open work: \(open.map(\.text).joined(separator: "; ")).")
    }
    return readableText(lines.joined(separator: "\n"))
  }

  static func missionMessageText(_ payload: MissionMessagePayload) -> String {
    guard let question = payload.question else {
      return readableText("Reported progress of the Mission \(payload.mission ?? "").")
    }
    let advice: [String] =
      switch payload.personAnswersIn {
      case .pane:
        [
          "The person answers in the app or here. When they answer here, first pipe their exact words, all of them, to: "
            + "prowl mission reply \(question.id) --text - --from-person",
          "When their answer is not clear, ask them. Do not guess.",
        ]
      case .app:
        [
          "The person answers only in the app. When they answer here, tell them to answer in the bell menu of Prowl, "
            + "and wait for that answer."
        ]
      case nil: []
      }
    return ([questionText(question)] + advice.map(readableText)).joined(separator: "\n")
  }

  static func missionCloseText(_ payload: MissionClosePayload) -> String {
    payload.replayed
      ? "The Mission \(payload.mission) was closed before."
      : "Closed the Mission \(payload.mission) and \(payload.panes.count) panes. "
        + "Its worktree and branch are still there. No Mission uses them now."
  }

  static func missionReopenText(_ payload: MissionReopenPayload) -> String {
    let pauseNote = payload.pause?.individual == .automatic ? " The automatic pause is still in effect." : ""
    var lines = ["Reopened the Mission \(payload.mission).\(pauseNote) It has no open task."]
    lines += payload.members.map { member in
      let place = member.target.map { "pane \($0.pane.id)" } ?? "gone"
      return "  \(member.name): \(place)" + (member.problem.map { ". \($0)" } ?? "")
    }
    lines += payload.warnings.map { "Warning: \($0.message)" }
    if let pause = payload.pause {
      lines.append(pause.reason)
    } else {
      lines.append(
        (payload.members.first?.problem == nil
          ? "Give the lead a new brief: " : "The lead is not ready for work. When it is, give it a new brief: ")
          + "prowl mission assign lead --mission \(payload.mission) --prompt -")
      lines.append("The person can also type the request into the pane of the lead.")
    }
    return readableText(lines.joined(separator: "\n"))
  }

  private static func goneParentText(_ mission: String) -> String {
    "The parent agent is gone, so results and questions wait for it. To bring it back: prowl mission resume \(mission). "
      + "The person can also decide on a result with prowl task accept or prowl task return, or choose a new parent "
      + "in the sidebar of Prowl."
  }

  /// `mission resume` tried to bring the parent back, so the same command is no advice. Its cause is in a line above.
  private static let parentNotBackText =
    "The parent agent did not come back, so results and questions wait for it. The person can decide on a result with "
    + "prowl task accept or prowl task return, or choose a new parent in the sidebar of Prowl."

  static func missionResumeText(_ payload: MissionResumePayload) -> String {
    func text(_ result: MissionResumePayload.Result) -> String {
      switch result {
      case .resumed: "resumed"
      case .newSession: "new session, because the last one cannot continue"
      case .live: "live, no change"
      case .waiting: "not confirmed yet"
      case .gone: "gone"
      case .failed: "did not start"
      }
    }
    func line(_ name: String, _ result: MissionResumePayload.Result, _ pane: String?, _ problem: String?) -> String {
      "\(name): \(text(result))" + (pane.map { ", pane " + $0 } ?? "") + (problem.map { ". \($0)" } ?? "")
    }
    var lines: [String] = []
    if let parent = payload.coordinator {
      lines.append(line("coordinator \(parent.agentID)", parent.result, parent.paneID, parent.problem))
    }
    for mission in payload.missions {
      lines.append("\(mission.id)  \(mission.name) (\(mission.state.rawValue))")
      if let pause = mission.pause { lines.append("  " + pause.reason) }
      if let problem = mission.problem { lines.append("  " + problem) }
      lines += mission.members.map { member in
        "  " + line(member.name, member.result, member.target?.pane.id, member.problem)
          + (member.continued.isEmpty ? "" : ", open tasks: \(member.continued.joined(separator: ", "))")
      }
      if mission.parent.gone == true, mission.state != .closed { lines.append("  " + parentNotBackText) }
    }
    lines += payload.warnings.map { "Warning: \($0.message)" }
    return readableText(lines.joined(separator: "\n"))
  }

  static func timelineText(_ page: MissionTimelinePayload) -> String {
    var lines: [String]
    if let index = page.coordinators {
      lines = index.map { item in
        let line = "\(item.sequence)  \(item.time)  \(item.coordinatorID)  \(item.lastEvent)"
        return line + note(item.agent, after: line) + "\n  " + item.requestPreview
      }
      if lines.isEmpty { lines.append("No coordinators.") }
      if let count = page.missingOwnership {
        lines.append("Events with an unknown coordinator: \(count). Their content is omitted.")
      }
    } else {
      lines = (page.events ?? []).map(timelineLine)
      if lines.isEmpty { lines.append("No events.") }
    }
    if let next = page.next { lines.append("More events: use --after \(next)") }
    return readableText(lines.joined(separator: "\n"))
  }

  private static func timelineLine(_ event: MissionTimelinePayload.Event) -> String {
    let actor = "by " + event.actor
    func subject(_ agent: AgentIdentity) -> String {
      let label = agent.agentID.map { "agent " + $0 } ?? "agent"
      return label + note(agent, after: label + " " + actor)
    }
    var fields = [String(event.sequence), event.time, event.kind]
    fields += [event.missionID, event.missionName, event.questionID, event.replyID].compactMap { $0 }
    if let agent = event.agent { fields.append(subject(agent)) }
    if let agent = event.otherAgent {
      let change = event.direction == "out" ? "handed to " : "taken over from "
      fields.append(change + subject(agent))
    }
    if let task = event.taskID { fields.append("task " + task) }
    if let number = event.submission { fields.append("submission \(number)") }
    fields.append(actor)
    var line = fields.joined(separator: "  ")
    if event.actorAgent?.agentID == nil || event.actorAgent?.agentID != (event.agent ?? event.otherAgent)?.agentID {
      line += note(event.actorAgent, after: line)
    }
    func indent(_ text: String) -> String { "\n  " + text.replacingOccurrences(of: "\n", with: "\n  ") }
    if let outcome = event.outcome { line += "  " + outcome }
    if let reason = event.reason {
      let message = event.kind == "coordinator.start_failed" && !["quit", "ended"].contains(reason)
      line += message ? indent(reason) : "  " + reason
    }
    if event.noRequest == true { line += indent("No request was submitted.") }
    if event.missingRequest == true { line += indent("The original request is unavailable.") }
    if event.missingFailure == true { line += indent("The failure reason is unavailable.") }
    if event.missingBrief == true {
      line += indent(event.kind == "mission.registered" ? "The initial brief is unavailable." : "The brief is unavailable.")
    }
    if event.textUnavailable == true { line += indent("The text of this event is unavailable.") }
    if let text = event.text {
      let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
      if let first = lines.firstIndex(where: { !$0.allSatisfy(\.isWhitespace) }) {
        line += indent(lines[first...].joined(separator: "\n"))
      }
    }
    return line
  }

  static func missionLogText(_ payload: MissionLogPayload) -> String {
    var lines = payload.events.map { event in
      "\(event.sequence)  \(event.time)  \(event.kind)" + (event.member.map { "  " + $0 } ?? "")
        + (event.task.map { "  " + $0 } ?? "") + "  \(event.actor)\(note(event.actorAgent, after: event.actor))"
    }
    if lines.isEmpty { lines = ["No events."] }
    if let next = payload.next { lines.append("More events: use --after \(next)") }
    return readableText(lines.joined(separator: "\n"))
  }

  static func messageText(_ payload: MessageCommandPayload) -> String {
    let verb = payload.status == .delivered ? "Delivered" : "Queued"
    var lines = [
      "\(verb) message \(payload.messageID)",
      "  delivery mode: \((payload.deliveryMode ?? .inline).rawValue)",
      "  pane: \(payload.target.pane.id)",
      "  sender: \(payload.sender)",
    ]
    if let reason = payload.queueReason { lines.append(queueReasonText(reason)) }
    return lines.joined(separator: "\n")
  }

  private static func queueReasonText(_ reason: DeliveryQueueReason) -> String {
    "  queue reason: \(reason.rawValue) (inspect the pane with prowl read before clearing input)"
  }

  static func agentWaitText(_ payload: AgentWaitCommandPayload) -> String {
    switch payload {
    case .dispatch(let wait):
      return [
        "Dispatch \(wait.receipt.id) \(wait.receipt.outcome.rawValue) (waited \(wait.waitedMilliseconds) ms)",
        "  pane: \(wait.target.pane.id)",
        "  summary: \(wait.receipt.summary)",
      ].joined(separator: "\n")
    case .condition(let wait):
      return [
        "Agent reached \(wait.condition.rawValue) after \(wait.waitedMilliseconds) ms",
        "  pane: \(wait.target.pane.id)",
        "  observation: \(wait.observation.status.rawValue) [\(wait.observation.confidence)] via \(wait.observation.source)",
      ].joined(separator: "\n")
    }
  }

  static func errorText(_ error: CommandError, command: String) -> String {
    var lines = ["error [\(error.code)]: \(error.message)"]
    if command == "sync", let details = try? error.details?.decode(as: SyncConflictDetails.self) {
      return (lines + [syncConflictText(details)]).joined(separator: "\n")
    }
    if command == "sync", let details = try? error.details?.decode(as: SyncFindingsDetails.self) {
      return (lines + details.findings.map { "  \(syncFindingText($0))" }).joined(separator: "\n")
    }
    if error.code == CLIErrorCode.closeProtected,
       let details = try? error.details?.decode(as: CloseProtectedDetails.self)
    {
      return (lines + protectedPaneLines(details.panes)
        + details.workflowSteps.map { "  pane \($0.paneID): workflow run \($0.runID), step \($0.step), role \($0.role)" })
        .joined(separator: "\n")
    }
    if command == "worktree.create" || command == "worktree.archive" || command == "worktree.list" {
      return (lines + worktreeErrorDetailLines(error)).joined(separator: "\n")
    }
    if command == "mission.resume", let details = try? error.details?.decode(as: MissionResumePayload.self) {
      return (lines + [missionResumeText(details)]).joined(separator: "\n")
    }
    if command == "agents.resume", let details = try? error.details?.decode(as: AgentsResumeErrorDetails.self) {
      if let reason = details.reason { lines.append("  reason: \(reason)") }
      if let cause = details.cause { lines.append("  cause: \(cause)") }
      if let pane = details.pane { lines.append("  pane: \(resumePaneLabel(pane))") }
      if let ids = details.dispatchIDs { lines.append("  dispatches not moved: \(ids.joined(separator: ", "))") }
      return lines.joined(separator: "\n")
    }
    if command == "agents.dispatch",
      let details = try? error.details?.decode(as: AgentDispatchErrorDetails.self)
    {
      lines.append("  pane: \(details.target.pane.id)")
      if let record = details.record {
        lines.append("  dispatch: \(record.id) (\(record.state.rawValue))")
      }
      if let observation = details.observation {
        lines.append(
          "  observation: \(observation.status.rawValue) [\(observation.confidence)] via \(observation.source)"
        )
      }
      if let input = details.input {
        lines.append("  input: \(input.reason.rawValue)" + (input.replaceable ? " (--on-draft replace clears it)" : ""))
        if let draft = input.draft {
          lines.append("  draft: \(draftExcerpt(draft.text))" + (draft.isComplete ? "" : " (partly hidden on screen)"))
        }
      }
      return lines.joined(separator: "\n")
    }
    guard command == "agents.wait",
      let details = try? error.details?.decode(as: AgentWaitErrorDetails.self)
    else {
      return lines[0]
    }

    switch details {
    case .dispatch(let wait):
      lines.append("  dispatch: \(wait.record.id) (\(wait.record.state.rawValue))")
      if let reason = wait.queueReason { lines.append(queueReasonText(reason)) }
      if let cause = wait.cause { lines.append("  cause: \(cause.rawValue)") }
      if let agentID = wait.agentID { lines.append("  agent: \(agentID) (prowl agents resume \(agentID))") }
      lines.append("  pane: \(wait.target.pane.id)")
      lines.append("  waited: \(wait.waitedMilliseconds) ms")
    case .condition(let wait):
      lines.append("  condition: \(wait.condition.rawValue)")
      if let target = wait.target {
        lines.append("  pane: \(target.pane.id)")
      }
      if let observation = wait.observation {
        lines.append(
          "  observation: \(observation.status.rawValue) [\(observation.confidence)] via \(observation.source)"
        )
      }
      lines.append("  waited: \(wait.waitedMilliseconds) ms")
    }
    return lines.joined(separator: "\n")
  }

  /// One line per Profile, then its description. An agent chooses a member with this text (docs-ai 103.045).
  static func renderProfiles(_ payload: ProfilesCommandPayload) -> String {
    guard !payload.profiles.isEmpty else { return "No Agent Profiles found." }
    return payload.profiles.map { profile in
      let enabled = profile.enabled ? "enabled".green : "disabled".dim
      let availability: String
      switch profile.availability.status {
      case .available:
        availability = "available".green
      case .unavailable:
        availability = "unavailable".yellow
      case .unknown:
        availability = "unknown".dim
      }
      let reason = profile.availability.reason.map { "  \($0.dim)" } ?? ""
      let tuning = [profile.model, profile.reasoningEffort].compactMap(\.self).joined(separator: " · ")
      let model = tuning.isEmpty ? "" : "  \(tuning)"
      let line =
        "\(profile.name.bold)  \(profile.runtime)\(model)  \(enabled)  \(availability)  \(profile.id.dim)\(reason)"
      let description = profile.description.map(readableText)?.split(separator: "\n", omittingEmptySubsequences: false) ?? []
      return ([line] + description.map { $0.isEmpty ? "" : "    \($0)" }).joined(separator: "\n")
    }.joined(separator: "\n")
  }

  /// One line per runtime, e.g. `Claude Code  claude  available  model, effort, modes: standard unrestricted`.
  static func renderProfileRuntimes(_ payload: ProfilesRuntimesCommandPayload) -> String {
    payload.runtimes.map { runtime in
      let availability: String
      switch runtime.availability.status {
      case .available:
        availability = "available".green
      case .unavailable:
        availability = "unavailable".yellow
      case .unknown:
        availability = "unknown".dim
      }
      var settings: [String] = []
      if runtime.supportsModel { settings.append("model") }
      if runtime.supportsReasoningEffort { settings.append("effort") }
      if !runtime.executionModes.isEmpty {
        settings.append("modes: \(runtime.executionModes.joined(separator: " "))")
      }
      if runtime.supportsProjectTrust == true { settings.append("folder trust") }
      let detail = settings.isEmpty ? "" : "  \(settings.joined(separator: ", ").dim)"
      return "\(runtime.name.bold)  \(runtime.runtime)  \(availability)\(detail)"
    }.joined(separator: "\n")
  }

  /// One line, e.g. `added: Reviewer  claude  <uuid>`, and the revision for the next change.
  static func renderProfileWrite(_ payload: ProfilesWriteCommandPayload, command: String) -> String {
    let verb: String
    if command == "profiles.update" {
      verb = "updated"
    } else {
      verb = payload.created == false ? "already present" : "added"
    }
    let profile = payload.profile
    var lines = ["\(verb): \(profile.name.bold)  \(profile.runtime)  \(profile.id.dim)"]
    if profile.effectiveExecutionMode == .unrestricted {
      lines.append("  mode: \("unrestricted".yellow)")
    }
    if profile.trustProjectFolders == true {
      lines.append("  trusts project folders")
    }
    if let revision = profile.revision {
      lines.append("  revision: \(revision)")
    }
    return lines.joined(separator: "\n")
  }

  /// One line per repository, e.g. `Prowl  /Users/me/Projects/Prowl  2026-12-05T08:00:00Z`.
  static func renderProjectSuggestions(_ payload: ProjectsSuggestCommandPayload) -> String {
    guard !payload.suggestions.isEmpty else {
      return "No repositories to suggest."
    }
    return payload.suggestions.map { suggestion in
      let modified = suggestion.modifiedAt.map { "  \($0.dim)" } ?? ""
      return "\(suggestion.name.bold)  \(suggestion.path)\(modified)"
    }.joined(separator: "\n")
  }

  /// `resolve`: e.g. `Prowl  git  /Users/me/Projects/Prowl  already added`.
  /// `add`: the same line after `added:` or `already present:`, and the worktree for `create`.
  static func renderProject(_ project: ProjectsCommandProject, command: String) -> String {
    var line = "\(project.name.bold)  \(project.kind)  \(project.root)"
    if command == "projects.add" {
      let verb = project.alreadyAdded ? "already present" : "added"
      line = "\(verb): \(line)"
    } else if project.alreadyAdded {
      line += "  \("already added".dim)"
    }
    var lines = [line]
    if let worktreeID = project.worktreeID {
      lines.append("  worktree: \(worktreeID)")
    }
    return lines.joined(separator: "\n")
  }

  /// E.g. `created: Prowl:swift-otter  /Users/me/Projects/Prowl-worktrees/swift-otter/`, then
  /// the id for `create tab` and the base ref.
  static func renderWorktreeCreate(_ payload: WorktreeCreateCommandPayload) -> String {
    let worktree = payload.worktree
    var lines = [
      "created: \(projectName(from: worktree.rootPath).cyan.bold)\(":".dim)\(worktree.name)  \(worktree.displayPath)",
      "  \("id:".dim) \(worktree.id)",
    ]
    if let baseRef = payload.baseRef {
      lines.append("  \("base:".dim) \(baseRef)")
    }
    return lines.joined(separator: "\n")
  }

  /// E.g. `archived: Prowl:swift-otter  /Users/me/Projects/Prowl-worktrees/swift-otter/`.
  static func renderWorktreeArchive(_ payload: WorktreeArchiveCommandPayload) -> String {
    let worktree = payload.worktree
    return "archived: \(projectName(from: worktree.rootPath).cyan.bold)\(":".dim)\(worktree.name)  \(worktree.displayPath)"
  }

  /// One line per worktree, e.g. `Prowl:main  /Users/me/Projects/Prowl/  main`. An archived
  /// worktree ends with `archived` and its archive date.
  static func renderWorktreeList(_ payload: WorktreeListCommandPayload) -> String {
    guard !payload.items.isEmpty else {
      return "No worktrees found."
    }
    return payload.items.map { item in
      let worktree = item.worktree
      var line = "\(projectName(from: worktree.rootPath).cyan.bold)\(":".dim)\(worktree.name)  \(worktree.displayPath)"
      if item.isMain {
        line += "  \("main".dim)"
      }
      if item.archived {
        line += "  \((["archived"] + (item.archivedAt.map { [$0] } ?? [])).joined(separator: " ").yellow)"
      }
      return line
    }.joined(separator: "\n")
  }

  static func worktreeWarningLines(_ warnings: [WorktreeCommandWarning]?) -> [String] {
    (warnings ?? []).map { "warning: [\($0.code.rawValue)] \($0.message)" }
  }

  /// The details of a `worktree` error: the output of git or of the archive script, the
  /// worktree that exists or is archived, the candidates of an ambiguous reference, the
  /// protected panes, or the operation that holds the worktree.
  static func worktreeErrorDetailLines(_ error: CommandError) -> [String] {
    guard let details = error.details else { return [] }
    if let archived = try? details.decode(as: WorktreeArchivedDetails.self) {
      return ["  worktree: \(archived.name)  \(archived.displayPath)", "  id: \(archived.id)"]
    }
    if let protected = try? details.decode(as: WorktreeProtectedDetails.self) {
      return protectedPaneLines(protected.panes)
    }
    if let created = try? details.decode(as: WorktreeCreatedDetails.self) {
      // `label:path` for a remote folder: a bare path would name a folder of this Mac.
      return ["  worktree: \(created.name)  \(created.displayPath)"] + (created.id.map { ["  id: \($0)"] } ?? [])
    }
    if let failed = try? details.decode(as: WorktreeOutputTailDetails.self) {
      return failed.outputTail.map { "  \($0)" } + (failed.keptBranch.map { ["  kept branch: \($0)"] } ?? [])
    }
    if let ambiguous = try? details.decode(as: WorktreeCandidatesDetails.self) {
      return ambiguous.candidates.map { "  \($0.name)  \($0.id)" }
    }
    return []
  }

  private static func protectedPaneLines(_ panes: [WorktreeProtectedPane]) -> [String] {
    panes.map { "  pane \($0.id): \($0.reasons.map(\.rawValue).joined(separator: ", "))" }
  }

  /// The folder, then one line per subfolder, e.g. `  Prowl/  repository, added`.
  static func renderFolders(_ payload: FoldersListCommandPayload) -> String {
    var lines = [payload.path.bold]
    if payload.entries.isEmpty {
      lines.append("  No subfolders.".dim)
    }
    for entry in payload.entries {
      var marks: [String] = []
      if entry.needsMac {
        marks.append("protected, not read".yellow)
      } else if !entry.isAccessible {
        marks.append("no access".yellow)
      }
      if entry.isRepository { marks.append("repository".green) }
      if entry.alreadyAdded { marks.append("added".dim) }
      let detail = marks.isEmpty ? "" : "  \(marks.joined(separator: ", "))"
      lines.append("  \(entry.name)/\(detail)")
    }
    if payload.omittedCount > 0 {
      lines.append("  \(payload.omittedCount) more not shown".dim)
    }
    return lines.joined(separator: "\n")
  }

  /// One line, e.g. `Canvas  showing  layout: tile  7 cards`.
  static func renderCanvas(_ payload: CanvasCommandPayload) -> String {
    let showing = payload.showing ? "showing".green : "hidden".dim
    let layout = payload.layout.map { "layout: \($0.bold)" } ?? "layout: \("not set".dim)"
    let cards = payload.cardCount == 1 ? "1 card" : "\(payload.cardCount) cards"
    return "\("Canvas".bold)  \(showing)  \(layout)  \(cards)"
  }

  private static func renderSkills(_ payload: SkillsCommandPayload) {
    switch payload {
    case .list(let list):
      print(skillsListText(list))
    case .install(let change):
      print(skillsChangeText(change, removing: false))
      renderSkillsNote(change)
    case .uninstall(let change):
      print(skillsChangeText(change, removing: true))
      renderSkillsNote(change)
    case .path(let path):
      print(path.skill.path)
    }
  }

  static func skillsListText(_ payload: SkillsListPayload) -> String {
    guard !payload.skills.isEmpty else { return "No bundled skills found." }
    return payload.skills.map { skill in
      let audience =
        skill.audience == .workflow
        ? "[workflow — not installable]".yellow
        : "[user]".dim
      var lines = ["\(skill.id.bold)  \(skill.name)  \(audience)"]
      for target in skill.targets {
        let detected = target.detected ? "" : "  \("(target not detected)".dim)"
        let destination = target.destination.map { "  \("→ \($0)".dim)" } ?? ""
        lines.append(
          "  \(target.id.padding(toLength: 7, withPad: " ", startingAt: 0))  "
            + "\(skillsStatusLabel(target))  "
            + "\(target.path.dim)\(destination)\(detected)"
        )
      }
      for profile in skill.profiles {
        let destination = profile.destination.map { "  \("→ \($0)".dim)" } ?? ""
        let synced = profile.synced ? ", synced" : ""
        lines.append(
          "  \("profile".padding(toLength: 7, withPad: " ", startingAt: 0))  "
            + "\(skillsProfileStatusLabel(profile))  "
            + "\(profile.path.dim)\(destination)  \("(\(profile.name), \(profile.runtime)\(synced))".dim)"
        )
      }
      return lines.joined(separator: "\n")
    }.joined(separator: "\n\n")
  }

  static func skillsChangeText(_ payload: SkillsChangePayload, removing: Bool) -> String {
    let profiles = payload.profiles ?? []
    guard !payload.results.isEmpty || !profiles.isEmpty else {
      return removing ? "Nothing to remove." : "Nothing to install."
    }
    func line(_ result: SkillsCommandResult, destination: String) -> String {
      let verb: String
      switch (removing, result.before) {
      case (true, _) where result.reason == .tracked: verb = skillsColumn("unchanged (tracked in sync)").yellow
      case (true, _) where result.reason != nil && result.destination != nil:
        verb = skillsColumn("unchanged (linked elsewhere)").yellow
      case (true, _) where result.reason != nil: verb = skillsColumn("unchanged (real file or dir)").yellow
      case (true, .notInstalled): verb = skillsColumn("not installed").dim
      case (true, _): verb = skillsColumn("removed").green
      case (false, .installed): verb = skillsColumn("unchanged").dim
      case (false, .broken): verb = skillsColumn("repaired").green
      case (false, .installedDifferentSource): verb = skillsColumn("replaced").green
      case (false, .notInstalled): verb = skillsColumn("installed").green
      }
      return "\(verb)  \(result.skill.bold) → \(destination)  \(result.path.dim)"
    }
    var lines = payload.results.map { line($0, destination: $0.target) }
    for profile in profiles {
      lines += profile.results.map { line($0, destination: "profile \(profile.name) (\(profile.runtime))") }
    }
    let problems = profiles.filter { $0.status != .done }
    for profile in problems {
      let status = profile.status == .skipped ? "skipped" : "conflict"
      lines.append(
        "! profile \(profile.name) (\(profile.runtime)) \(status): \(profile.message ?? profile.path)".yellow)
    }
    if !problems.isEmpty {
      lines.append("! \(problems.count) profile(s) skipped.".yellow)
    }
    return lines.joined(separator: "\n")
  }

  private static func skillsProfileStatusLabel(_ profile: SkillsCommandProfileStatus) -> String {
    switch (profile.status, profile.reason) {
    case (.installed, _): skillsColumn("installed").green
    case (.notInstalled, _): skillsColumn("not installed").dim
    case (.installedDifferentSource, _): skillsColumn("different link path").yellow
    case (.broken, _): skillsColumn("broken link").red
    case (.skipped, _): skillsColumn("skipped (no home yet)").yellow
    case (.conflict, .tracked?): skillsColumn("conflict (tracked in sync)").red
    case (.conflict, .syncUnavailable?): skillsColumn("conflict (sync repository)").red
    case (.conflict, .sourceNotApp?): skillsColumn("conflict (not an app bundle)").red
    case (.conflict, .notIgnored?): skillsColumn("conflict (not ignored by Git)").red
    case (.conflict, .homeUnsafe?): skillsColumn("conflict (home folder)").red
    case (.conflict, .skillsUnsafe?): skillsColumn("conflict (skills folder)").red
    case (.conflict, _) where profile.destination != nil: skillsColumn("conflict (linked elsewhere)").red
    case (.conflict, _): skillsColumn("conflict (real file or dir)").red
    }
  }

  private static func renderSkillsNote(_ payload: SkillsChangePayload) {
    guard let note = payload.note else { return }
    FileHandle.standardError.write(Data("note: \(note)\n".utf8))
  }

  private static func skillsStatusLabel(_ target: SkillsCommandTargetStatus) -> String {
    switch target.status {
    case .installed: skillsColumn("installed").green
    case .notInstalled: skillsColumn("not installed").dim
    case .installedDifferentSource where target.destination != nil: skillsColumn("linked elsewhere").yellow
    case .installedDifferentSource: skillsColumn("real file or directory").yellow
    case .broken: skillsColumn("broken link").red
    }
  }

  /// Pads before coloring so ANSI escapes do not skew column alignment.
  private static func skillsColumn(_ text: String) -> String {
    text.padding(toLength: 28, withPad: " ", startingAt: 0)
  }

  private static func renderAgentsRead(_ payload: AgentReadCommandPayload) {
    if let data = agentReadResultOnlyData(payload) {
      FileHandle.standardOutput.write(data)
      return
    }
    print(agentReadSnapshotText(payload))
  }

  static func agentReadResultOnlyData(_ payload: AgentReadCommandPayload) -> Data? {
    guard payload.outputMode == .resultOnly, let text = payload.result.text else { return nil }
    return Data(text.utf8)
  }

  static func agentReadSnapshotText(_ payload: AgentReadCommandPayload) -> String {
    var lines = [
      "Agent: \(payload.agent.type)",
      "Status: \(payload.agent.status.rawValue)",
    ]
    if let reason = payload.agent.detectionReason {
      lines.append("Reason: \(reason)")
    }
    lines.append("Changed: \(payload.agent.lastChangedAt)")

    let result = payload.result
    if let error = result.error {
      lines.append("Result: \(result.state.rawValue) (\(error.code))")
    } else {
      lines.append("Result: \(result.state.rawValue)")
    }

    if let blocker = payload.blocker {
      lines.append("")
      lines.append("## Blocker")
      lines.append(blocker.text)
    }
    if let text = result.text {
      lines.append("")
      lines.append("## Latest result")
      lines.append(text)
    }
    return lines.joined(separator: "\n")
  }

  private static func agentStatusLabel(_ status: AgentsCommandStatus) -> String {
    switch status {
    case .blocked:
      return "Blocked".red.bold
    case .working:
      return "Working".green
    case .done:
      return "Done".dim
    case .idle:
      return "Idle".dim
    }
  }

  private static func renderTab(_ payload: TabCommandPayload) -> String {
    let wt = payload.target.worktree
    let tab = payload.target.tab
    let pane = payload.target.pane
    let projectName = projectName(from: wt.path)
    let verb =
      switch payload.action {
      case .create: "Created tab"
      case .close: "Closed tab"
      }

    var lines: [String] = []
    lines.append(
      "\(verb) \(projectName.cyan.bold)\(":".dim)\(wt.name) → \(tab.title.yellow)"
      + "  \(tab.id.dim)"
    )
    lines.append("  \("pane:".dim) \(pane.title.green)  \(pane.id.dim)")
    if let cwd = pane.cwd {
      lines.append("  \("cwd:".dim) \(cwd)")
    }
    return lines.joined(separator: "\n")
  }

  private static func renderLifecycleWarnings(_ payload: LifecycleCommandPayload) {
    guard let warnings = payload.warnings else { return }
    for warning in warnings {
      let source = warning.runtime.map { "\($0): " } ?? ""
      let line = "warning: [\(warning.code.rawValue)] \(source)\(warning.message)\n"
      FileHandle.standardError.write(Data(line.utf8))
    }
  }

  private static func renderLifecycle(_ payload: LifecycleCommandPayload, command: String) -> String {
    let wt = payload.target.worktree
    let tab = payload.target.tab
    let pane = payload.target.pane
    let projectName = projectName(from: wt.path)
    let verb = command == "create" ? "Created" : "Closed"

    switch payload.resource {
    case .tab:
      var lines = [
        "\(verb) tab \(projectName.cyan.bold)\(":".dim)\(wt.name) → \(tab.title.yellow)"
          + "  \(tab.id.dim)",
        "  \("pane:".dim) \(pane.title.green)  \(pane.id.dim)",
      ]
      if let launch = payload.launch {
        lines.append("  \("profile:".dim) \(launch.profileName)  \("agent:".dim) \(launch.agent)")
      }
      if let dispatch = payload.dispatch {
        lines.append("  \("dispatch:".dim) \(dispatch.id)")
      }
      return lines.joined(separator: "\n")
    case .pane:
      var lines = [
        "\(verb) pane \(projectName.cyan.bold)\(":".dim)\(wt.name) → \(pane.title.green)"
          + "  \(pane.id.dim)"
      ]
      if let anchor = payload.anchor, let direction = payload.direction {
        lines.append("  \("anchor:".dim) \(anchor.pane.id.dim)  \("direction:".dim) \(direction.rawValue)")
      }
      if let launch = payload.launch {
        lines.append("  \("profile:".dim) \(launch.profileName)  \("agent:".dim) \(launch.agent)")
      }
      if let dispatch = payload.dispatch {
        lines.append("  \("dispatch:".dim) \(dispatch.id)")
      }
      return lines.joined(separator: "\n")
    }
  }

  private static func renderPane(_ payload: PaneCommandPayload) -> String {
    let wt = payload.target.worktree
    let pane = payload.target.pane
    let projectName = projectName(from: wt.path)
    let verb =
      switch payload.action {
      case .close: "Closed pane"
      }

    var lines: [String] = []
    lines.append(
      "\(verb) \(projectName.cyan.bold)\(":".dim)\(wt.name) → \(pane.title.green)"
      + "  \(pane.id.dim)"
    )
    if let cwd = pane.cwd {
      lines.append("  \("cwd:".dim) \(cwd)")
    }
    return lines.joined(separator: "\n")
  }

  private static func renderSend(_ payload: SendCommandPayload) -> String {
    let wt = payload.target.worktree
    let pane = payload.target.pane
    let input = payload.input

    let projectName = projectName(from: wt.path)
    var lines: [String] = []

    lines.append(
      "Sent to \(projectName.cyan.bold)\(":".dim)\(wt.name) → \(pane.title.green)"
      + "  \(pane.id.dim)"
    )

    let enterLabel = input.trailingEnterSent ? "yes".green : "no".dim
    lines.append(
      "  \("source:".dim) \(input.source)"
      + "  \("chars:".dim) \(input.characters)"
      + "  \("bytes:".dim) \(input.bytes)"
      + "  \("enter:".dim) \(enterLabel)"
    )

    if let wait = payload.wait {
      let exitLabel: String
      if let code = wait.exitCode {
        exitLabel = code == 0 ? "0".green : "\(code)".red.bold
      } else {
        exitLabel = "n/a".dim
      }
      let durationLabel = formatDurationMs(wait.durationMs)
      lines.append("  \("exit:".dim) \(exitLabel)  \("duration:".dim) \(durationLabel)")
    } else {
      lines.append("  \("wait:".dim) \("none (fire-and-forget)".dim)")
    }

    if let capture = payload.capture {
      let truncLabel = capture.truncated ? " (truncated)".yellow : ""
      lines.append(
        "  \("capture:".dim) \(capture.lineCount) lines"
        + " (\(capture.source.rawValue)\(truncLabel))"
      )
      if !capture.text.isEmpty {
        lines.append("  \("--- output ---".dim)")
        let outputLines = capture.text.split(separator: "\n", omittingEmptySubsequences: false)
        let maxDisplay = 100
        for line in outputLines.prefix(maxDisplay) {
          lines.append("  \(line)")
        }
        if outputLines.count > maxDisplay {
          lines.append("  \("... (\(outputLines.count - maxDisplay) more lines)".dim)")
        }
      }
    }

    return lines.joined(separator: "\n")
  }

  private static func renderFocus(_ payload: FocusCommandPayload) -> String {
    let wt = payload.target.worktree
    let tab = payload.target.tab
    let pane = payload.target.pane

    let projectName = projectName(from: wt.path)
    let frontLabel = payload.broughtToFront ? "yes".green : "no".red.bold
    let requestedValue = payload.requested.value ?? "current"

    var lines: [String] = []
    lines.append(
      "Focused \(projectName.cyan.bold)\(":".dim)\(wt.name) → \(pane.title.green)"
      + "  \(pane.id.dim)"
    )
    lines.append(
      "  \("requested:".dim) \(payload.requested.selector.rawValue)=\(requestedValue)"
      + "  \("resolved:".dim) \(payload.resolvedVia.rawValue)"
      + "  \("front:".dim) \(frontLabel)"
    )
    lines.append("  \("tab:".dim) \(tab.title)  \(tab.id.dim)")
    if let cwd = pane.cwd {
      lines.append("  \("cwd:".dim) \(cwd)")
    }
    return lines.joined(separator: "\n")
  }

  private static func renderKey(_ payload: KeyCommandPayload) -> String {
    let wt = payload.target.worktree
    let pane = payload.target.pane

    let projectName = projectName(from: wt.path)
    var lines: [String] = []

    lines.append(
      "Key sent to \(projectName.cyan.bold)\(":".dim)\(wt.name) → \(pane.title.green)"
      + "  \(pane.id.dim)"
    )

    let categoryLabel = payload.key.category.rawValue
    let deliveredLabel =
      payload.delivery.delivered == payload.delivery.attempted
      ? "\(payload.delivery.delivered)".green
      : "\(payload.delivery.delivered)".red.bold
    lines.append(
      "  \("token:".dim) \(payload.key.normalized)"
      + "  \("category:".dim) \(categoryLabel)"
      + "  \("repeat:".dim) \(payload.requested.repeat)"
      + "  \("delivered:".dim) \(deliveredLabel)/\(payload.delivery.attempted)"
    )

    return lines.joined(separator: "\n")
  }

  private static func renderRead(_ payload: ReadCommandPayload) -> String {
    let wt = payload.target.worktree
    let pane = payload.target.pane
    let projectName = projectName(from: wt.path)

    let requestedLabel: String
    if let last = payload.last {
      requestedLabel = "last \(last)"
    } else {
      requestedLabel = "snapshot"
    }
    let truncatedLabel = payload.truncated ? "yes".yellow : "no".green

    var lines: [String] = []
    lines.append(
      "Read from \(projectName.cyan.bold)\(":".dim)\(wt.name) → \(pane.title.green)"
      + "  \(pane.id.dim)"
    )
    lines.append(
      "  \("mode:".dim) \(payload.mode.rawValue)"
      + " (\(requestedLabel))"
      + "  \("source:".dim) \(payload.source.rawValue)"
      + "  \("truncated:".dim) \(truncatedLabel)"
      + "  \("lines:".dim) \(payload.lineCount)"
    )

    if let stabilized = payload.stabilized {
      let stableLabel = stabilized ? "yes".green : "timed out".yellow
      lines.append(
        "  \("stable:".dim) \(stableLabel)"
        + "  \("waited:".dim) \(formatDurationMs(payload.waitedMs ?? 0))"
        + "  \("samples:".dim) \(payload.samples ?? 0)"
      )
    }

    if let cwd = pane.cwd {
      lines.append("  \("cwd:".dim) \(cwd)")
    }

    if !payload.text.isEmpty {
      lines.append("")
      lines.append(payload.text)
    }

    return lines.joined(separator: "\n")
  }

  private static func formatDurationMs(_ ms: Int) -> String {
    if ms < 1000 {
      return "\(ms)ms"
    }
    let seconds = ms / 1000
    if seconds < 60 {
      return "\(seconds).\(String(format: "%03d", ms % 1000))s"
    }
    let minutes = seconds / 60
    let remainingSeconds = seconds % 60
    return remainingSeconds > 0 ? "\(minutes)m \(remainingSeconds)s" : "\(minutes)m"
  }

  private static func projectName(from path: String) -> String {
    let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
    return trimmed.split(separator: "/").last.map(String.init) ?? path
  }

  private static func normalizeTrailingSlash(_ path: String) -> String {
    path.hasSuffix("/") ? String(path.dropLast()) : path
  }
}
