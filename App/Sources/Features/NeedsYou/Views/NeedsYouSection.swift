import ComposableArchitecture
import ProwlCLIShared
import SwiftUI

/// The open items of the person, above the notifications. A view of them closes none.
struct NeedsYouSection: View {
  let store: StoreOf<NeedsYouFeature>
  let items: [NeedsYouItem]
  /// The popover opens on hover. Until a click pins it, no field can take the keyboard from the terminal.
  let isPinned: Bool
  /// Pins the popover, so it stays open while the person writes.
  let onEdit: () -> Void
  @Environment(\.hasPaneOfNeedsYouItem) private var hasPane

  static let width: CGFloat = 400

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      ForEach(items, id: \.version) { item in
        NeedsYouRow(
          item: item,
          draft: Binding(
            get: { store.drafts[item.version, default: ""] },
            set: { text in
              onEdit()
              store.send(.draftChanged(version: item.version, text))
            }),
          failure: store.failures[item.version],
          isLost: store.state.isLost(item),
          isRenewed: store.renewed.contains(item.version),
          isConfirming: store.confirming.contains(item.version),
          isPinned: isPinned,
          isShown: store.shown == item.version,
          hasPane: hasPane(item),
          onEdit: onEdit,
          canSend: { store.state.canSend($0, to: item) },
          onAnswer: { answer in
            onEdit()
            store.send(.answerTapped(answer, version: item.version))
          },
          onCancel: { store.send($0 ? .cancelConfirmed(version: item.version) : .cancelKept(version: item.version)) },
          onOpenPane: { store.send(.openPaneTapped(version: item.version)) },
          onDismiss: { store.send(.dismissTapped(version: item.version)) }
        )
        if item.version != items.last?.version { Divider() }
      }
    }
  }
}

extension EnvironmentValues {
  /// Whether "Open Pane" has a pane to open. The live `TerminalClient` is only in the store, so a view cannot ask it.
  @Entry var hasPaneOfNeedsYouItem: @MainActor (NeedsYouItem) -> Bool = { _ in true }
}

/// The results that nobody settled in time, closed at first. They give the bell no color (docs-ai 103.050).
struct OldResultsSection: View {
  let store: StoreOf<NeedsYouFeature>
  let isPinned: Bool
  let onEdit: () -> Void
  @State private var isExpanded = false

  var body: some View {
    let items = store.old
    VStack(alignment: .leading, spacing: 12) {
      Button {
        // The popover changes its size below the pointer, so it must not close when the pointer leaves it.
        onEdit()
        isExpanded.toggle()
      } label: {
        HStack(spacing: 6) {
          Image(systemName: "chevron.right")
            .font(.caption2.weight(.semibold))
            .rotationEffect(.degrees(isExpanded ? 90 : 0))
            .accessibilityHidden(true)
          Text("Older Results")
          Text(items.count, format: .number)
            .monospacedDigit()
          Spacer(minLength: 0)
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .help(isExpanded ? "Hide the older results" : "Show results that waited for a day without a decision")
      .accessibilityValue(isExpanded ? Text("Expanded") : Text("Collapsed"))
      .accessibilityIdentifier("needs-you-older")
      if isExpanded { NeedsYouSection(store: store, items: items, isPinned: isPinned, onEdit: onEdit) }
    }
  }
}

private struct NeedsYouRow: View {
  let item: NeedsYouItem
  @Binding var draft: String
  let failure: NeedsYouFailure?
  let isLost: Bool
  /// The text of the person is about an older version of the item.
  let isRenewed: Bool
  /// The person clicked "Cancel Task", and the row asks again.
  let isConfirming: Bool
  let isPinned: Bool
  /// The person asked for this item in the Missions page, so the text must not go to the first one.
  let isShown: Bool
  /// False when the pane of "Open Pane" is closed.
  let hasPane: Bool
  let onEdit: () -> Void
  let canSend: (NeedsYouAnswer) -> Bool
  let onAnswer: (NeedsYouAnswer) -> Void
  let onCancel: (_ isConfirmed: Bool) -> Void
  let onOpenPane: () -> Void
  let onDismiss: () -> Void
  @State private var isExpanded = false
  @FocusState private var isWriting: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        Text(verbatim: item.title)
          .font(.subheadline.weight(.medium))
        Spacer(minLength: 0)
        Text(item.time, format: .relative(presentation: .named))
          .font(.caption)
          .foregroundStyle(.secondary)
        if item.agentID != nil, !item.isInPane {
          Button("Open Pane", systemImage: "arrow.up.forward.square", action: onOpenPane)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .disabled(!hasPane)
            .help(hasPane ? "Go to the pane of this agent" : "The pane is closed")
        }
      }
      Text(verbatim: item.text)
        .font(.callout)
        .textSelection(.enabled)
        .lineLimit(isExpanded ? nil : NeedsYouText.shortLineCount)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
      if NeedsYouText.isLong(item.text, width: NeedsYouSection.width) {
        Button(isExpanded ? "Show Less" : "Show More") {
          isExpanded.toggle()
        }
        .buttonStyle(.link)
        .font(.caption)
        .help(isExpanded ? "Show the first lines only" : "Show the complete text")
      }
      if isLost { lostAnswer } else { answer }
    }
  }

  @ViewBuilder
  private var answer: some View {
    if isRenewed { warning(item.renewal) }
    if item.takesText { textField }
    if let failure { warning(failure.message) }
    if isConfirming { NeedsYouCancelConfirmation(onCancel: onCancel) } else { answers }
  }

  private var textField: some View {
    TextField(item.answerPrompt, text: $draft, axis: .vertical)
      .textFieldStyle(.roundedBorder)
      .lineLimit(1...6)
      .focused($isWriting)
      .disabled(!isPinned)
      .overlay {
        if !isPinned {
          Color.clear
            .contentShape(.rect)
            .onTapGesture(perform: write)
            .accessibilityHidden(true)
        }
      }
      .onChange(of: isShown && isPinned, initial: true) { if $1 { write() } }
      .accessibilityIdentifier("needs-you-text")
  }

  private var answers: some View {
    HStack {
      Spacer(minLength: 0)
      if item.isInPane {
        Button("Open Pane", action: onOpenPane)
          .buttonStyle(.borderedProminent)
          .disabled(!hasPane)
          .help(hasPane ? "Go to the pane that waits for you" : "The pane is closed")
          .accessibilityIdentifier("needs-you-open-pane")
      }
      ForEach(item.answers, id: \.self) { answer in
        button(answer)
          .disabled(!canSend(answer))
          .help(answer.help)
          .accessibilityIdentifier("needs-you-\(answer.identifier)")
      }
    }
  }

  /// The person can copy the text, because the answer went to nobody.
  @ViewBuilder
  private var lostAnswer: some View {
    if !draft.isEmpty {
      Text(verbatim: draft)
        .font(.callout)
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }
    warning(item.lostAnswer)
    HStack {
      Spacer(minLength: 0)
      Button("Dismiss", action: onDismiss)
        .help("Remove this item from the list")
        .accessibilityIdentifier("needs-you-dismiss")
    }
  }

  private func warning(_ message: String) -> some View { NeedsYouWarning(message: message) }

  @ViewBuilder
  private func button(_ answer: NeedsYouAnswer) -> some View {
    let isUsual = answer == item.answers.last
    if isUsual {
      Button(answer.label) { onAnswer(answer) }
        .buttonStyle(.borderedProminent)
    } else {
      Button(answer.label, role: answer == .cancel ? .destructive : nil) { onAnswer(answer) }
    }
  }

  private func write() {
    onEdit()
    // The field accepts the focus only after the update that enables it.
    Task { isWriting = true }
  }
}

struct NeedsYouWarning: View {
  let message: String

  var body: some View {
    Text(verbatim: message)
      .font(.caption)
      .foregroundStyle(.red)
      .fixedSize(horizontal: false, vertical: true)
  }
}

/// In the row, because a click in a dialog can close the popover. A double click on the first "Cancel Task" must not
/// confirm it, so the last step is at the other edge of the row and starts after a moment.
struct NeedsYouCancelConfirmation: View {
  let onCancel: (_ isConfirmed: Bool) -> Void
  @State private var isReady = false

  var body: some View {
    NeedsYouWarning(message: String(localized: "Cancel this task? It ends without a result, and you cannot undo this."))
    HStack {
      Button("Cancel Task", role: .destructive) { onCancel(true) }
        .disabled(!isReady)
        .help("End the task without a result")
        .accessibilityIdentifier("needs-you-cancel-confirm")
      Spacer(minLength: 0)
      Button("Keep Task") { onCancel(false) }
        .help("Go back and change nothing")
        .accessibilityIdentifier("needs-you-cancel-keep")
    }
    .task {
      try? await Task.sleep(for: .milliseconds(500))
      isReady = true
    }
  }
}

/// Whether the row must cut a text. A wide character needs more lines than a narrow one, so the text is measured.
enum NeedsYouText {
  static let shortLineCount = 6

  static func isLong(_ text: String, width: CGFloat, style: NSFont.TextStyle = .callout) -> Bool {
    // More than six lines of the narrowest letters need no measure.
    guard text.utf16.count < 2_000 else { return true }
    let font = NSFont.preferredFont(forTextStyle: style)
    // SwiftUI can break a line a little earlier. A button too many is better than a hidden line.
    let size = NSSize(width: width - 12, height: .greatestFiniteMagnitude)
    func height(_ text: String) -> CGFloat {
      (text as NSString).boundingRect(
        with: size, options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font]
      ).height
    }
    let short = height(Array(repeating: "汉", count: shortLineCount).joined(separator: "\n"))
    return height(text) > short + 1
  }
}

extension NeedsYouItem {
  /// The empty text field says what its text is for.
  var answerPrompt: LocalizedStringKey {
    switch kind {
    case .question(.judgment): "Your answer"
    case .question(.approval): "Add a condition or a reason (optional)"
    case .question(.returnLimit), .result:
      if attempt != nil && answers.contains(.accept) {
        "What must change, or why you accept this version"
      } else {
        "What must change (for Return)"
      }
    case .leadGone, .gate, .paused: ""
    }
  }
}

extension NeedsYouAnswer {
  var identifier: String { if case .recover(let recovery) = self { "\(recovery)" } else { "\(self)" } }

  var label: LocalizedStringKey {
    switch self {
    case .reply: "Reply"
    case .approve: "Approve"
    case .decline: "Decline"
    case .accept: "Accept"
    case .return: "Return"
    case .cancel: "Cancel Task"
    case .recover(let recovery): "\(recovery.label)"
    case .continueMission: "Continue Mission"
    }
  }

  var help: LocalizedStringKey {
    switch self {
    case .reply: "Send your answer to the agent"
    case .approve: "Tell the agent that it can continue"
    case .decline: "Tell the agent that you do not approve"
    case .accept: "Accept this result and end the task"
    case .return: "Send the task back with your text as the reason"
    case .cancel: "End the task without a result"
    case .recover(let recovery): "\(recovery.help)"
    case .continueMission: "End the pause, so Prowl wakes the agents again"
    }
  }
}
