# Canvas View

> A zoomable board where every agent is a live, interactive terminal card —
> watch them all at once, and broadcast one command to every selected agent.

**Keywords:** canvas, board, cards, grid, zoom, pan, broadcast, multi-select, select all, arrange, organize, tile, fill, expand card, bird's-eye, overview of agents

**Related:** [view-modes](view-modes.md) · [shelf](shelf.md) · [terminal](terminal.md) · [active-agents](active-agents.md) · [keyboard-shortcuts](../reference/keyboard-shortcuts.md)

## What it is

Canvas turns every open terminal tab into a **card** floating on an infinite,
zoomable board. Each card is a **live, fully interactive terminal** — not a
screenshot — so you can watch several agents work simultaneously, then click into
any card to type. A card whose task just finished **lights up** so you can see at
a glance who's done.

**Toggle Canvas:** `⌘⌥↩` (`toggle_canvas`). Toggling has no effect if no worktrees
are open.

## The signature feature: broadcast to every agent

Canvas lets you **type a command once and send it to many agents at once**:

1. **Select multiple cards.** `⌘`-click cards to add them to the selection, or
   press **`⌘⌥A` (Select All Cards)**. With two or more selected, Canvas enters
   **broadcasting** mode (the toolbar shows "Broadcasting to N cards").
2. **Type into the primary (focused) card.** What you type — text and submitted
   commands — is **mirrored to every selected card**.
3. Great for "run the tests", "commit", "`/clear`", "continue", etc. across a
   whole fleet of agents in one keystroke.

`prowl send` and `prowl key` affect only the pane the command targets, even
when broadcasting is on. This includes the Enter that `prowl send` adds. The same
is true for a message or a shell command that you send from a phone. Single keys
from the key bar of the phone still go to all selected cards.

Selection controls:
- `⌘`-click a card body → toggle it in/out of the selection.
- `⌘`-click a terminal link → open it. Recognized links take priority over card
  multi-selection, including when `⌘` is held across repeated clicks.
- **Click (without `⌘`)** an already-selected card → make it the **primary** (the
  one you type into) without deselecting the rest. (`⌘`-clicking a selected card
  instead *removes* it from the selection.)
- Click empty canvas → clear the selection. **Esc** also clears it while
  broadcasting (two or more cards selected).

## Working with cards

| Operation | How |
|-----------|-----|
| Focus (enter) a card | Single-click its body |
| Navigate between cards | `⌘⌃↑` / `⌘⌃↓` / `⌘⌃←` / `⌘⌃→` — jump to the nearest card in that direction (spatial, based on card positions) |
| Move a card | Drag its title bar |
| Resize a card | Drag its edges/corners |
| Expand / restore a card | `⌘⌥E`, double-click the title bar, or the title-bar expand button — fills the viewport with that card; click the dimmed background or `⌘⌥E` again to restore |
| Close a card (its tab) | The **×** in the card title bar |
| Right-click a card's title bar | Context menu: Rename Tab, Change Icon, Close Tab, Close Other/All Tabs in This Worktree |
| Pan the board | Drag empty space (or middle-drag) |
| Zoom | `⌘` + scroll, or pinch (≈0.25×–2×) |

## Arranging the board

- **`⌘⌥A` Select All Cards** — select every card (entering broadcast).
- **`⌘⌥R` Arrange Cards** — bin-pack the existing cards to fit the viewport's
  aspect ratio, preserving each card's size, then fit-to-view.
- **`⌘⌥G` Organize Cards** — reset every card to a uniform grid (≈√N columns) at a
  default size and center them.
- **`⌘⌥T` Tile Cards** — resize every card to tile and fill the viewport, like an
  automatic window manager. Cards form a balanced grid whose orientation follows
  the window: a wide window spreads them into rows (2 cards → left/right, 5 →
  top 2 / bottom 3), a tall window stacks them into columns. Each line fills its
  full extent, so the cards use as much area as possible. The zoom adapts to card
  count: a few cards stay at native scale (large, detailed), while many cards zoom
  out so each keeps a readable terminal surface (more rows/columns at smaller text
  — enough to follow what each agent is doing).

These also appear as toolbar buttons. There's a `?` help popover (bottom-left)
explaining pan/zoom/expand — hover the button to reveal it, move away to dismiss,
or click to pin it open.

### The board remembers your layout

Arrange, Organize, and Tile are **modes**, not one-shot commands. The active one
is highlighted in the toolbar (its tooltip says so), and Canvas keeps applying it:

- **Adding or closing a card** lays every card out again, so a tiled board stays
  tiled and an organized board stays a grid. New cards appear in place while the
  others glide to their new spots. If the view showed the whole board, it fits
  the board again; if you had zoomed or panned, your zoom is kept and the view
  follows the focused card.
- **Resizing the window** (or toggling the sidebar) lays the cards out again
  once the size settles.
- **While a card is expanded or being resized**, nothing moves; the layout
  catches up afterwards.

**Dragging or resizing a card** switches the board to **freeform**: no layout
button is highlighted, every card stays where you put it, and a new card goes
to a free spot next to the focused card. Press any layout button to go back to
an automatic layout. The mode is saved with the card positions.

Automation can do the same from the command line: `prowl canvas layout tile --show`
switches to Canvas and tiles every card, and `prowl canvas status --json` reports the
current layout (see [cli](cli.md#prowl-canvas)).

## Toolbar actions

The main toolbar tracks the focused card. Its center status area shows the same
PR/check summary, toast, or time hint as Normal view, and the right-side Run
Script / Custom Command buttons run against the focused card's worktree. `⌘⌃G`
(`open_pull_request`, "Open on Code Host") opens that card's PR when it has one,
or the repository page otherwise.

## Visual cues

- **Focused card:** bright accent border. **Selected (multi-select):** medium
  accent border. **Unselected:** faint border.
- **Finished/unread task:** the card title bar turns orange.
- During selection/broadcast, non-focused cards get a subtle shield overlay so you
  don't accidentally type into the wrong one.
- The left nav band is tinted with the focused card's repository color
  (`windowTintMode`).

### Agent Island completion reminders

Clicking an Agent Island **Done** reminder keeps the existing Canvas navigation: Prowl comes
forward and focuses the target card and pane. The completion becomes read once that terminal
is the actual keyboard responder in its key, visible window and some of the terminal intersects
its visible viewport. A focused pane completely outside the viewport stays unread until navigation
brings it back. Partial visibility is sufficient; no minimum visible percentage is required.
A logical focus request alone,
an inactive window, or a hidden/detached terminal does not count as viewing it. Other cards
and splits are not acknowledged merely because they are selected or receive broadcast input.
**Blocked** reminders remain until the agent leaves the blocked state.

## Layout & sizing

- Default card size adapts to screen width (roughly 800×550 on a 14", larger on a
  27"). Cards have generous min/max bounds and snap-animate on resize.
- On first entry, cards are laid out with the `canvasDefaultLayout` setting.
  Positions, sizes, z-order, and the layout mode are persisted across launches
  (in `UserDefaults`) and restored when you return to Canvas.
- **New cards never cover existing ones.** In an automatic layout every card is
  laid out again (see above). In freeform, a tab created while Canvas is showing
  (`⌘T`, New Terminal in the palette, the sidebar, or `prowl create tab`) gets a
  free spot next to the focused card — to its right, else below it, else the
  nearest free spot — without moving any other card. Creating several tabs in a
  row lines them up next to each other, however fast you press `⌘T`.
- **The new card takes focus and comes into view.** The canvas pans just enough to
  show it, zooming out only if the card does not fit in the visible canvas. An
  expanded card is restored first. Tabs created with
  `prowl create tab --background` never take focus; in freeform they also leave
  the view alone, while an automatic layout still re-lays the board out.
- **A card brought back with undo** returns to its old spot unless another card
  now sits there; then it gets a free spot like a new card.
- Closing a card's last tab prunes it; focus advances to a neighbor.

## Many agents at once

Canvas is built for scale: the grid grows with the number of cards, Arrange packs
them to your viewport, and you can zoom out to see everything then zoom into a
region. Cards are real terminals, so the ones off-screen are occlusion-managed for
performance.

## Settings that affect Canvas

- `defaultViewMode` — launch directly into Canvas.
- `canvasDefaultLayout` — the layout a fresh Canvas starts in: `uniform`
  (Arrange: same-size cards packed to fit) or `tile` (resize cards to fill the
  screen, the default). After that, Canvas keeps the layout you last chose, or
  freeform once you move a card.
- `windowTintMode` / repository colors — card and nav tinting.
- `showRunButtonInToolbar` — whether the Run button appears in the Canvas toolbar.

## Keyboard card navigation

`⌘⌃↑` / `⌘⌃↓` / `⌘⌃←` / `⌘⌃→` move focus to the **nearest card** in
that direction, based on the 2D card positions on the board. If the target card
is partially off-screen, the canvas pans smoothly to reveal it without changing
the zoom level. These are the same key combos used for worktree/book navigation
in Normal and Shelf views — in Canvas they switch to spatial navigation
automatically.

## When to recommend Canvas vs Shelf

- **Canvas** = spatial, see-everything, broadcast to many. Best when you're
  supervising a fleet or fanning the same command out.
- **Shelf** = linear, keyboard-fast triage of many worktrees one at a time.

See [view-modes](view-modes.md) for the comparison.

## Gotchas for agents

- Broadcasting requires **≥2 selected cards**; it mirrors what's typed into the
  **primary** card.
- Toggling Canvas with nothing open is a no-op.
- A "card" maps to a **tab**, identified by `tab.id` — the same ID the
  [`prowl` CLI](cli.md) uses.
