import AppKit
import SwiftUI

/// Tells that agents stopped when Prowl last quit, and how to resume them (docs-ai 103.028).
/// It only informs: Prowl does not resume an agent by itself.
struct StoppedAgentsNotice: View {
  let count: Int
  let onDismiss: () -> Void
  @State private var isHelpPresented = false

  var body: some View {
    HStack(spacing: 0) {
      Button {
        isHelpPresented.toggle()
      } label: {
        HStack(spacing: 7) {
          Image(systemName: "clock.arrow.circlepath")
            .foregroundStyle(.orange)
            .accessibilityHidden(true)
          VStack(alignment: .leading, spacing: 1) {
            Text("^[\(count) agent](inflect: true) stopped at quit")
              .font(.callout)
            Text("How to resume…")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          .lineLimit(1)
          Spacer(minLength: 0)
        }
        .contentShape(.rect)
      }
      .help("Show the commands that list and resume these agents")
      .accessibilityIdentifier("active-agents-stopped-notice")
      .popover(isPresented: $isHelpPresented, arrowEdge: .trailing) {
        StoppedAgentsHelp(count: count)
      }

      Button(action: onDismiss) {
        Image(systemName: "xmark")
          .font(.caption2)
          .foregroundStyle(.secondary)
          .frame(width: 20, height: 20)
          .contentShape(.rect)
      }
      .help("Hide until the next launch")
      .accessibilityLabel("Dismiss")
      .accessibilityIdentifier("active-agents-stopped-notice-dismiss")
    }
    .buttonStyle(.plain)
    .padding(.leading, 8)
    .padding(.trailing, 4)
    .padding(.vertical, 6)
    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
  }
}

private struct StoppedAgentsHelp: View {
  let count: Int

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("^[\(count) agent](inflect: true) stopped when Prowl quit")
        .font(.headline)
      Text("Prowl can resume their conversations. List the agents, then resume the ones that you need.")
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
      CopyableCommand(command: "prowl agents --gone")
      CopyableCommand(command: "prowl agents resume", argument: "<agent-id>")
    }
    .padding(16)
    .frame(width: 340)
  }
}

private struct CopyableCommand: View {
  let command: String
  /// Shown, but neither copied nor selectable: the shell reads the brackets of a placeholder as a redirection.
  var argument: String?
  @State private var isCopied = false

  var body: some View {
    HStack(spacing: 0) {
      Text(verbatim: command)
        .textSelection(.enabled)
      if let argument {
        Text(verbatim: " " + argument)
          .foregroundStyle(.secondary)
      }
      Spacer(minLength: 8)
      Button {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(argument == nil ? command : command + " ", forType: .string)
        isCopied = true
      } label: {
        Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
          .foregroundStyle(.secondary)
          .frame(width: 20, height: 20)
          .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .help("Copy the command")
      .accessibilityLabel("Copy \(command)")
    }
    .font(.callout.monospaced())
    .padding(.horizontal, 8)
    .padding(.vertical, 4)
    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
    .task(id: isCopied) {
      guard isCopied, (try? await Task.sleep(for: .seconds(2))) != nil else { return }
      isCopied = false
    }
  }
}
