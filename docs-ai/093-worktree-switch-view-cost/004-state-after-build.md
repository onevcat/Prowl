# 093.004 — A Terminal View Creates Its State After It Is Built

## Context

With Shelf as the view at launch, Prowl stopped at each launch on macOS 27.0.1:

```
AG::precondition_failure
GraphHost.flushTransactions
ObservationRegistrar.willSet
WorktreeTerminalManager.state(for:runSetupScriptIfNew:)
ShelfOpenBookView.init
ShelfView.openBookArea
```

`state(for:)` creates the terminal state of a worktree that has none, and writes it to the observed `states`. The
terminal views called it in `init`, so the write happened while SwiftUI built the view. SwiftUI then tried to update the
observers of `states` inside that update, and AttributeGraph aborted. The saved layout usually creates the states before
the view appears. A worktree that is not in the saved layout has no state at that time.

Before `447b92678`, the views called `state(for:)` in `body`. That is also a part of the update, so a return to it
is no fix.

## Change

`WorktreeTerminalStateView` resolves the state for both terminal views, `WorktreeTerminalTabsView` and
`ShelfOpenBookView`. Its `init` and `body` only read. All writes are in `onAppear`, after the update: a new state, and
also the font size and the setup script request of an existing state, which are observed data too. The terminal view
comes after these writes, in the same layout, so its first tab gets the setup script and no frame is empty.

The view keeps the state in `@State`. After a prune, a parent that builds the same view again thus does not create an
empty state for the removed worktree. `body` still does not read the terminal states (`447b92678`).

The terminal views consume the focus request when the terminal appears, not when the empty view before it does.
