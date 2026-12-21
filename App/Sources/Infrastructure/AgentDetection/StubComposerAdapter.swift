#if DEBUG
  import Foundation

  nonisolated struct StubComposerAdapter: AgentComposerAdapter {
    let agent = DetectedAgent.stub
    let name = "Prowl Stub"
    let clearPlan = AgentComposerClearPlan.unsupported

    func pasteConfirmation(for purpose: AgentLinePurpose) -> AgentPasteConfirmation? {
      purpose == .dispatch ? .required : nil
    }

    func read(_ snapshot: AgentScreenSnapshot, styledSnapshot: () -> String?) -> AgentComposerReading {
      let marker = "Stub>"
      guard let start = snapshot.lines.firstIndex(where: { $0.hasPrefix(marker) }) else { return .unrecognized }
      var rows = snapshot.lines[start...]
      while rows.last?.isEmpty == true { rows = rows.dropLast() }
      let text = rows.joined(separator: "\n").dropFirst(marker.count)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      if text.isEmpty { return .empty }
      return .draft(.init(text: text, isComplete: rows.count == 1))
    }
  }
#endif
