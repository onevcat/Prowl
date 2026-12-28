import ComposableArchitecture
import ProwlCLIShared
import SwiftUI

/// The open items of the person, above the notifications. A view of them closes none.
struct NeedsYouSection: View {
  let store: StoreOf<NeedsYouFeature>
  /// The popover opens on hover. Until a click pins it, no field can take the keyboard from the terminal.
  let isPinned: Bool
  /// Pins the popover, so it stays open while the person writes.
  let onEdit: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Needs You")
        .font(.headline)
      ForEach(store.items, id: \.version) { item in
        NeedsYouRow(
          item: item,
          draft: Binding(
            get: { store.drafts[item.version, default: ""] },
            set: { text in
              onEdit()
              store.send(.draftChanged(version: item.version, text))
            }),
          failure: store.failures[item.version],
          isPinned: isPinned,
          onEdit: onEdit,
          canSend: { store.state.canSend($0, to: item) },
          onAnswer: { answer in
            onEdit()
            store.send(.answerTapped(answer, version: item.version))
          },
          onOpenPane: { store.send(.openPaneTapped(version: item.version)) }
        )
        if item.version != store.items.last?.version { Divider() }
      }
    }
  }
}

private struct NeedsYouRow: View {
  let item: NeedsYouItem
  @Binding var draft: String
  let failure: NeedsYouFailure?
  let isPinned: Bool
  let onEdit: () -> Void
  let canSend: (NeedsYouAnswer) -> Bool
  let onAnswer: (NeedsYouAnswer) -> Void
  let onOpenPane: () -> Void
  @State private var isExpanded = false
  @FocusState private var isWriting: Bool

  private static let shortLineCount = 6

  private var isLong: Bool {
    item.text.count > 400
      || item.text.split(separator: "\n", omittingEmptySubsequences: false).count > Self.shortLineCount
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        Text(verbatim: item.title)
          .font(.subheadline.weight(.medium))
        Spacer(minLength: 0)
        Text(item.time, format: .relative(presentation: .named))
          .font(.caption)
          .foregroundStyle(.secondary)
        if item.agentID != nil {
          Button("Open Pane", systemImage: "arrow.up.forward.square", action: onOpenPane)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("Go to the pane of this agent")
        }
      }
      Text(verbatim: item.text)
        .font(.callout)
        .textSelection(.enabled)
        .lineLimit(isExpanded ? nil : Self.shortLineCount)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
      if isLong {
        Button(isExpanded ? "Show Less" : "Show More") {
          isExpanded.toggle()
        }
        .buttonStyle(.link)
        .font(.caption)
        .help(isExpanded ? "Show the first lines only" : "Show the complete text")
      }
      TextField(prompt, text: $draft, axis: .vertical)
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
        .accessibilityIdentifier("needs-you-text")
      if let failure {
        Text(verbatim: failure.message)
          .font(.caption)
          .foregroundStyle(.red)
          .fixedSize(horizontal: false, vertical: true)
      }
      HStack {
        Spacer(minLength: 0)
        ForEach(item.answers, id: \.self) { answer in
          button(answer)
            .disabled(!canSend(answer))
            .help(answer.help)
            .accessibilityIdentifier("needs-you-\(answer)")
        }
      }
    }
  }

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

  private var prompt: LocalizedStringKey {
    switch item.kind {
    case .question(.judgment): "Your answer"
    case .question(.approval): "Add a condition or a reason (optional)"
    case .question(.returnLimit), .result: "What must change (for Return)"
    }
  }
}

extension NeedsYouAnswer {
  fileprivate var label: LocalizedStringKey {
    switch self {
    case .reply: "Reply"
    case .approve: "Approve"
    case .decline: "Decline"
    case .accept: "Accept"
    case .return: "Return"
    case .cancel: "Cancel Task"
    }
  }

  fileprivate var help: LocalizedStringKey {
    switch self {
    case .reply: "Send your answer to the agent"
    case .approve: "Tell the agent that it can continue"
    case .decline: "Tell the agent that you do not approve"
    case .accept: "Accept this result and end the task"
    case .return: "Send the task back with your text as the reason"
    case .cancel: "End the task without a result"
    }
  }
}
