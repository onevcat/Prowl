import SwiftUI

struct MergedWorktreeCleanupView: View {
  let cleanup: MergedWorktreeCleanup
  let onSelectionChanged: (Worktree.ID, Bool) -> Void
  let onDeleteBranchChanged: (Bool) -> Void
  let onArchive: () -> Void
  let onDelete: () -> Void
  let onClose: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: 6) {
        Text(title)
          .font(.headline)
        Text(message)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }

      if !visibleItems.isEmpty {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(visibleItems) { item in
              row(for: item)
                .padding(.vertical, 6)
              if item.id != visibleItems.last?.id {
                Divider()
              }
            }
          }
          .padding(.horizontal, 8)
        }
        .frame(minHeight: 120, maxHeight: 360)
        .background(.background.secondary, in: .rect(cornerRadius: 6))
      }

      if cleanup.phase == .selecting {
        selectionOptions
      }

      actionButtons
    }
    .padding(24)
    .frame(width: 600)
    .interactiveDismissDisabled(isRunning)
  }

  // MARK: - Rows

  /// While selecting, every worktree; afterwards, only the ones the operation works on.
  private var visibleItems: [MergedWorktreeCleanup.Item] {
    cleanup.phase == .selecting ? Array(cleanup.items) : cleanup.selectedItems
  }

  @ViewBuilder
  private func row(for item: MergedWorktreeCleanup.Item) -> some View {
    if cleanup.phase == .selecting {
      Toggle(
        isOn: Binding(
          get: { item.isSelected },
          set: { onSelectionChanged(item.id, $0) }
        )
      ) {
        rowContent(for: item)
      }
      .toggleStyle(.checkbox)
      .help(item.isSelected ? "Exclude \(item.name) from the cleanup" : "Include \(item.name) in the cleanup")
    } else {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        outcomeIcon(for: item.outcome)
          .frame(width: 16)
        rowContent(for: item)
      }
    }
  }

  private func rowContent(for item: MergedWorktreeCleanup.Item) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        if item.isPinned {
          Image(systemName: "pin.fill")
            .font(.caption)
            .foregroundStyle(.secondary)
            .help("Pinned worktree")
            .accessibilityLabel("Pinned")
        }
        Text(item.name)
          .lineLimit(1)
          .truncationMode(.middle)
          .layoutPriority(1)
        Spacer(minLength: 8)
        if let style = PullRequestBadgeStyle.style(state: item.pullRequestState, number: item.pullRequestNumber) {
          PullRequestBadgeView(text: style.text, color: style.color)
        }
        if item.isMerged {
          Text("Merged")
            .font(.caption)
            .foregroundStyle(PullRequestBadgeStyle.mergedColor)
        }
        if let lineChanges = item.lineChanges {
          WorktreeRowChangeCountView(presentation: lineChanges, isSelected: false)
            .help(
              [String(localized: "Uncommitted changes"), lineChanges.incompleteCountDescription]
                .compactMap { $0 }
                .joined(separator: "\n")
            )
        }
      }
      Text(item.path)
        .font(.caption.monospaced())
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.middle)
        .help(item.path)
      if let detail = outcomeDetail(for: item.outcome) {
        Text(detail)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  @ViewBuilder
  private func outcomeIcon(for outcome: MergedWorktreeCleanup.Outcome?) -> some View {
    switch outcome {
    case nil:
      ProgressView()
        .controlSize(.small)
    case .archived, .deleted:
      Image(systemName: "checkmark.circle.fill")
        .foregroundStyle(.green)
        .accessibilityLabel("Done")
    case .deletedKeepingBranch:
      Image(systemName: "checkmark.circle")
        .foregroundStyle(.orange)
        .accessibilityLabel("Deleted, branch kept")
    case .failed:
      Image(systemName: "xmark.circle.fill")
        .foregroundStyle(.red)
        .accessibilityLabel("Failed")
    case .skipped:
      Image(systemName: "minus.circle")
        .foregroundStyle(.secondary)
        .accessibilityLabel("Skipped")
    }
  }

  private func outcomeDetail(for outcome: MergedWorktreeCleanup.Outcome?) -> String? {
    switch outcome {
    case .deletedKeepingBranch:
      String(localized: "The branch was kept because git branch -d could not delete it safely.")
    case .failed(let message):
      message
    case .skipped:
      String(localized: "Skipped because the worktree changed before the operation reached it.")
    case nil, .archived, .deleted:
      nil
    }
  }

  // MARK: - Options and buttons

  private var selectionOptions: some View {
    VStack(alignment: .leading, spacing: 6) {
      Toggle(
        "Also delete local branches when deleting",
        isOn: Binding(
          get: { cleanup.deleteBranch },
          set: { onDeleteBranchChanged($0) }
        )
      )
      .help("Try to delete each local branch with git branch -d after removing its worktree.")

      Text(
        """
        Merged worktrees without uncommitted changes are selected. Deleting a worktree discards \
        its uncommitted changes. Archived worktrees stay on disk.
        """
      )
      .font(.footnote)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
    }
  }

  @ViewBuilder
  private var actionButtons: some View {
    let selectedCount = cleanup.selectedItems.count
    HStack {
      Spacer()
      switch cleanup.phase {
      case .selecting:
        Button("Cancel", role: .cancel) {
          onClose()
        }
        .keyboardShortcut(.cancelAction)
        .help("Close without changes (Esc)")

        Button("Archive \(selectedCount)") {
          onArchive()
        }
        .keyboardShortcut(.defaultAction)
        .disabled(selectedCount == 0)
        .help("Archive the selected worktrees (↩)")

        Button("Delete \(selectedCount)", role: .destructive) {
          onDelete()
        }
        .disabled(selectedCount == 0)
        .help("Delete the selected worktrees and their directories")
      case .running:
        Button("Close") {
          onClose()
        }
        .help("Close this window; the remaining worktrees are still processed")
      case .finished:
        Button("Done") {
          onClose()
        }
        .keyboardShortcut(.defaultAction)
        .help("Close (↩)")
      }
    }
  }

  // MARK: - Copy

  private var isRunning: Bool {
    if case .running = cleanup.phase { true } else { false }
  }

  private var title: String {
    switch cleanup.phase {
    case .selecting:
      String(localized: "Clean Up Merged Worktrees")
    case .running(.archive):
      String(localized: "Archiving Worktrees…")
    case .running(.delete):
      String(localized: "Deleting Worktrees…")
    case .finished(.archive):
      String(localized: "Archive Finished")
    case .finished(.delete):
      String(localized: "Delete Finished")
    }
  }

  private var message: String {
    let total = cleanup.items.count
    switch cleanup.phase {
    case .selecting:
      if total == 0 {
        return String(localized: "\(cleanup.repositoryName) has no worktrees to clean up.")
      }
      return String(
        localized: "\(cleanup.mergedItemCount) of \(total) worktrees in \(cleanup.repositoryName) are merged.")
    case .running:
      let selected = cleanup.selectedItems
      let done = selected.count(where: { $0.outcome != nil })
      return String(localized: "\(done) of \(selected.count) done.")
    case .finished(let operation):
      return finishedSummary(for: operation)
    }
  }

  private func finishedSummary(for operation: MergedWorktreeCleanup.Operation) -> String {
    let outcomes = cleanup.selectedItems.compactMap(\.outcome)
    let succeeded = outcomes.count(where: { [.archived, .deleted, .deletedKeepingBranch].contains($0) })
    let keptBranches = outcomes.count(where: { $0 == .deletedKeepingBranch })
    let failed = outcomes.count(where: { if case .failed = $0 { true } else { false } })
    let skipped = outcomes.count(where: { $0 == .skipped })
    var parts: [String] =
      switch operation {
      case .archive:
        [String(localized: "Archived \(succeeded) worktrees.")]
      case .delete:
        [String(localized: "Deleted \(succeeded) worktrees.")]
      }
    if keptBranches > 0 {
      parts.append(String(localized: "Kept \(keptBranches) branches."))
    }
    if failed > 0 {
      parts.append(String(localized: "\(failed) failed."))
    }
    if skipped > 0 {
      parts.append(String(localized: "\(skipped) skipped."))
    }
    return parts.joined(separator: " ")
  }
}
