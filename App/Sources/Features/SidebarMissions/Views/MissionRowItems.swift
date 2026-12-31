import ComposableArchitecture
import SwiftUI

/// The items of the person in the open row of a Mission (docs-ai 103.045). They are the ones of Needs You, with the
/// same draft and the same answer on its way, so a decision in one place ends the item in the other.
struct MissionRowItems: View {
  let row: MissionRow
  let store: StoreOf<NeedsYouFeature>
  let onWriting: (Bool) -> Void

  var body: some View {
    ForEach(store.items.filter { $0.missionID == row.id && $0.isInMissionRow }, id: \.version) { item in
      MissionRowItem(
        item: item,
        blocker: item.isResult ? row.resultBlocker : nil,
        answers: row.answers(to: item),
        showsBlocker: !row.isReasonTheResult,
        closeReason: item.isResult ? row.summary.mergeCloseReason : nil,
        store: store,
        onWriting: onWriting)
    }
  }
}

/// The questions of a coordinator, which belong to no Mission.
struct MissionCoordinatorItems: View {
  let row: MissionCoordinator
  let store: StoreOf<NeedsYouFeature>

  var body: some View {
    let items = store.items.filter { $0.coordinatorID == row.id && $0.isQuestion }
    ForEach(items, id: \.version) { item in
      MissionRowItem(
        item: item, blocker: nil, answers: item.answers.reversed(), showsBlocker: false, closeReason: nil,
        showsText: !(item.version == items.first?.version && row.showsQuestion), store: store, onWriting: { _ in })
    }
  }
}

extension MissionRow {
  /// Open work stops the accept of a result, so the row does not offer it. The usual answer is the first, because the
  /// buttons of the row start at its leading edge.
  func answers(to item: NeedsYouItem) -> [NeedsYouAnswer] {
    item.answers.filter { $0 != .accept || !item.isResult || resultBlocker == nil }.reversed()
  }

  /// Then the reason names the open work too.
  fileprivate var isReasonTheResult: Bool { if case .resultDecision = summary.reason { true } else { false } }
}

extension NeedsYouItem {
  /// The row has its own buttons for a lead that is gone, and the agents of a gate are in its list.
  fileprivate var isInMissionRow: Bool {
    switch kind {
    case .question, .result, .paused: true
    case .leadGone, .gate: false
    }
  }

  fileprivate var isResult: Bool { if case .result = kind { true } else { false } }
  fileprivate var isQuestion: Bool { if case .question = kind { true } else { false } }
}

private struct MissionRowItem: View {
  let item: NeedsYouItem
  /// The open work that stops the accept.
  let blocker: String?
  let answers: [NeedsYouAnswer]
  let showsBlocker: Bool
  let closeReason: String?
  /// False when the reason of the row is this text.
  var showsText = true
  let store: StoreOf<NeedsYouFeature>
  let onWriting: (Bool) -> Void
  @State private var isExpanded = false
  @State private var textWidth: CGFloat = 0
  @FocusState private var isFocused: Bool

  private static let textInset: CGFloat = 8

  var body: some View {
    let version = item.version
    VStack(alignment: .leading, spacing: 6) {
      if showsText { text }
      if let blocker, showsBlocker { note(String(localized: "You cannot accept this result yet.") + " " + blocker) }
      if let closeReason { note(closeReason) }
      if store.state.isLost(item) {
        lostAnswer
      } else {
        if store.renewed.contains(version) { NeedsYouWarning(message: item.renewal) }
        if let failure = store.failures[version] { NeedsYouWarning(message: failure.message) }
        if store.confirming.contains(version) {
          NeedsYouCancelConfirmation {
            store.send($0 ? .cancelConfirmed(version: version) : .cancelKept(version: version))
          }
          .onDisappear { store.send(.cancelKept(version: version)) }
        } else if store.writing.contains(version) {
          field
          MissionRowButtons { writingButtons }
        } else {
          MissionRowButtons { buttons }
        }
      }
    }
    .controlSize(.small)
    .padding(.bottom, 6)
  }

  // MARK: - Text

  private var text: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(verbatim: item.isQuestion ? MissionRow.firstLine(of: item.text) ?? "" : item.text)
        .font(.caption)
        .textSelection(.enabled)
        .lineLimit(isExpanded ? nil : NeedsYouText.shortLineCount)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { textWidth = $0 }
      // Needs You has all of a question.
      if !item.isQuestion, textWidth > 0, NeedsYouText.isLong(item.text, width: textWidth, style: .caption1) {
        Button(isExpanded ? "Show Less" : "Show More") { isExpanded.toggle() }
          .buttonStyle(.link)
          .font(.caption)
          .help(isExpanded ? "Show the first lines only" : "Show the complete text")
      }
    }
    .padding(.horizontal, Self.textInset)
    .padding(.vertical, 6)
    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
  }

  private func note(_ text: String) -> some View {
    Text(verbatim: text)
      .font(.caption)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
  }

  // MARK: - Answers

  @ViewBuilder
  private var buttons: some View {
    if item.isQuestion {
      Button("Answer…") { store.send(.showTapped(version: item.version)) }
        .buttonStyle(.borderedProminent)
        .help("Open this item in Needs You")
        .accessibilityIdentifier("mission-answer")
    } else {
      ForEach(answers, id: \.self) { answer in
        if answer == .return {
          Button("Return…") { store.send(.writingStarted(version: item.version)) }
            .disabled(store.sending.contains(item.version))
            .help("Send the work back with a reason")
            .accessibilityIdentifier("mission-return")
        } else {
          button(answer)
        }
      }
    }
  }

  @ViewBuilder
  private var writingButtons: some View {
    // A gate that did not check this version makes the reason of an accept necessary too.
    ForEach(answers.filter { $0 == .return || $0 == .accept && item.attempt != nil }, id: \.self) { button($0) }
    Button("Cancel") { stopWriting() }
      .help("Close the text field and keep its text")
      .accessibilityIdentifier("mission-return-cancel")
  }

  @ViewBuilder
  private func button(_ answer: NeedsYouAnswer) -> some View {
    let label = answer == .continueMission ? LocalizedStringKey("End Automatic Pause") : answer.label
    Group {
      if answer == .accept {
        Button(label) { send(answer) }
          .buttonStyle(.borderedProminent)
      } else {
        Button(label, role: answer == .cancel ? .destructive : nil) { send(answer) }
      }
    }
    .disabled(!store.state.canSend(answer, to: item))
    .help(answer.help)
    .accessibilityIdentifier("mission-\(answer.identifier)")
  }

  private func send(_ answer: NeedsYouAnswer) {
    store.send(.rowAnswerTapped(answer, version: item.version))
  }

  private var field: some View {
    TextField(
      item.answerPrompt,
      text: Binding(
        get: { store.drafts[item.version, default: ""] },
        set: { store.send(.draftChanged(version: item.version, $0)) }),
      axis: .vertical
    )
    .textFieldStyle(.roundedBorder)
    .font(.caption)
    .lineLimit(2...6)
    .focused($isFocused)
    .onExitCommand(perform: stopWriting)
    // Command-Shift-Delete deletes a worktree. The command is off now, and AppKit would delete the line instead. The
    // event has U+007F, but `KeyEquivalent.delete` is U+0008.
    .onKeyPress(keys: ["\u{7F}"], phases: [.down, .repeat]) {
      $0.modifiers.isSuperset(of: [.command, .shift]) ? .handled : .ignored
    }
    .onChange(of: isFocused) { onWriting($1) }
    // The field accepts the focus only after the update that adds it.
    .task { isFocused = true }
    .onDisappear { onWriting(false) }
    .accessibilityIdentifier("mission-return-text")
  }

  private func stopWriting() {
    isFocused = false
    store.send(.writingEnded(version: item.version))
  }

  /// The person can copy the text, because the answer went to nobody.
  @ViewBuilder
  private var lostAnswer: some View {
    if let draft = store.drafts[item.version] {
      Text(verbatim: draft)
        .font(.caption)
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }
    NeedsYouWarning(message: NeedsYouItem.lostAnswer)
    Button("Dismiss") { store.send(.dismissTapped(version: item.version)) }
      .help("Remove this item from the row")
      .accessibilityIdentifier("mission-dismiss")
  }
}

/// The sidebar can be narrow, and a label must not be cut.
struct MissionRowButtons<Content: View>: View {
  @ViewBuilder let content: Content

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 6) { content }.fixedSize()
      VStack(alignment: .leading, spacing: 4) { content }
    }
  }
}
