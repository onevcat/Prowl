import SwiftUI

struct MergedWorktreeCleanupView: View {
  let cleanup: MergedWorktreeCleanup
  let onSelectionChanged: (Worktree.ID, Bool) -> Void
  let onDeleteBranchChanged: (Bool) -> Void
  let onArchive: () -> Void
  let onDelete: () -> Void
  let onDeleteConfirmed: () -> Void
  let onDeleteCancelled: () -> Void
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

      if cleanup.phase == .selecting, !cleanup.items.isEmpty {
        selectAllToggle
          .padding(.horizontal, 8)
      }

      if !visibleItems.isEmpty {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(visibleItems) { item in
              row(for: item)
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
    .sheet(
      isPresented: Binding(
        get: { cleanup.isConfirmingDelete },
        set: { isPresented in
          if !isPresented {
            onDeleteCancelled()
          }
        }
      )
    ) {
      MergedWorktreeDeleteConfirmationView(
        cleanup: cleanup,
        onDeleteBranchChanged: onDeleteBranchChanged,
        onCancel: onDeleteCancelled,
        onDelete: onDeleteConfirmed
      )
    }
  }

  // MARK: - Rows

  /// While selecting, every worktree; afterwards, only the ones the operation works on.
  private var visibleItems: [MergedWorktreeCleanup.Item] {
    cleanup.phase == .selecting ? Array(cleanup.items) : cleanup.selectedItems
  }

  /// Checked when every worktree is selected, mixed when some are. A click on the mixed state
  /// selects every worktree; a click on the checked state clears the selection.
  private var selectAllToggle: some View {
    Toggle(
      sources: cleanup.items.map { item in
        Binding(
          get: { item.isSelected },
          set: { onSelectionChanged(item.id, $0) }
        )
      },
      isOn: \.self
    ) {
      Text("Select All")
    }
    .toggleStyle(.checkbox)
    .disabled(cleanup.isCheckingRemovalRisks)
    .help("Select or deselect all worktrees")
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
        // The full row width and its padding are part of the label, so a click anywhere on the
        // row toggles it.
        rowContent(for: item)
          .padding(.vertical, 6)
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(.rect)
      }
      .toggleStyle(.checkbox)
      .disabled(item.removalCheck == .running)
      .help(item.isSelected ? "Exclude \(item.name) from the cleanup" : "Include \(item.name) in the cleanup")
    } else {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        outcomeIcon(for: item.outcome)
          .frame(width: 16)
        rowContent(for: item)
      }
      .padding(.vertical, 6)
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
        if item.removalCheck == .running {
          ProgressView()
            .controlSize(.mini)
            .help("Checking for work that exists only in this worktree")
        }
        if let style = PullRequestBadgeStyle.style(state: item.pullRequestState, reference: item.pullRequestReference) {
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
      if cleanup.phase == .selecting, case .finished(let risks) = item.removalCheck {
        ForEach(Array(risks.enumerated()), id: \.offset) { _, risk in
          riskText(risk)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      if let detail = outcomeDetail(for: item.outcome) {
        Text(detail)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private func riskText(_ risk: GitRemovalRisk) -> Text {
    switch (risk.kind, risk.submodulePath) {
    case (.unpushedCommits(let count), nil):
      Text("^[\(count) commit](inflect: true) not on a remote")
    case (.unpushedCommits(let count), let path?):
      Text("Submodule \(path): ^[\(count) commit](inflect: true) not on a remote")
    case (.uncommittedFiles(let count), nil):
      Text("^[\(count) uncommitted file](inflect: true)")
    case (.uncommittedFiles(let count), let path?):
      Text("Submodule \(path): ^[\(count) uncommitted file](inflect: true)")
    case (.unverifiable, let path):
      Text("Submodule \(path ?? "") cannot be checked")
    case (.checkFailed(let message), _):
      Text("Check failed: \(message)")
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
    Text(
      """
      Worktrees without work that exists only in them are selected: every commit is on a remote \
      or in a merged pull request, and nothing is uncommitted, also in submodules. Deleting a \
      worktree discards its uncommitted changes and ignored files. Archived worktrees stay on disk.
      """
    )
    .font(.footnote)
    .foregroundStyle(.secondary)
    .fixedSize(horizontal: false, vertical: true)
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
        .disabled(selectedCount == 0 || cleanup.isCheckingRemovalRisks)
        .help("Archive the selected worktrees (↩)")

        Button("Delete \(selectedCount)…", role: .destructive) {
          onDelete()
        }
        .disabled(selectedCount == 0 || cleanup.isCheckingRemovalRisks)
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
      if cleanup.isCheckingRemovalRisks {
        return String(
          localized: "Checking \(total) worktrees in \(cleanup.repositoryName) for work that exists only in them…")
      }
      let safe = cleanup.safeItemCount
      return String(
        localized: "\(safe) of \(total) worktrees in \(cleanup.repositoryName) can be removed without losing work.")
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

/// The last step before a batch delete, in the style of the single worktree delete confirmation.
private struct MergedWorktreeDeleteConfirmationView: View {
  let cleanup: MergedWorktreeCleanup
  let onDeleteBranchChanged: (Bool) -> Void
  let onCancel: () -> Void
  let onDelete: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: 6) {
        Text(title)
          .font(.headline)
        Text(message)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }

      Toggle(
        "Also delete local branches",
        isOn: Binding(
          get: { cleanup.deleteBranch },
          set: { onDeleteBranchChanged($0) }
        )
      )
      .help("Try to delete each local branch with git branch -d after removing its worktree.")

      Text(
        """
        Protected branches are kept. Branches that git branch -d cannot delete safely are kept \
        and reported. Your choice is remembered for the next delete.
        """
      )
      .font(.footnote)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)

      HStack {
        Spacer()
        Button("Cancel", role: .cancel) {
          onCancel()
        }
        .keyboardShortcut(.cancelAction)
        .help("Cancel (Esc)")

        Button("Delete", role: .destructive) {
          onDelete()
        }
        .keyboardShortcut(.defaultAction)
        .help("Delete the selected worktrees (↩)")
      }
    }
    .padding(24)
    .frame(width: 420)
  }

  private var selectedItems: [MergedWorktreeCleanup.Item] { cleanup.selectedItems }

  private var title: String {
    if selectedItems.count == 1, let item = selectedItems.first {
      return String(localized: "Delete \(item.name)?")
    }
    return String(localized: "Delete \(selectedItems.count) worktrees?")
  }

  private var message: String {
    let removal =
      selectedItems.count == 1
      ? String(localized: "The worktree directory will be removed.")
      : String(localized: "Their worktree directories will be removed.")
    let riskyCount = selectedItems.count(where: \.holdsLocalWork)
    guard riskyCount > 0 else { return removal }
    let warning =
      riskyCount == 1
      ? String(localized: "1 of them holds work that exists only in it, which will be lost.")
      : String(localized: "\(riskyCount) of them hold work that exists only in them, which will be lost.")
    return removal + " " + warning
  }
}
