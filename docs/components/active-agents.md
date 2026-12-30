# Active Agents Panel

> Workflow UI is enabled by default. Start Prowl with `PROWL_WORKFLOW_UI=0` to hide its UI and skill row; CLI workflow and skill commands remain available. The switch is read at process startup.

> A live list of every running agent across all worktrees, with status and
> one-click jump-to-agent. Your mission-control roster.

**Keywords:** active agents, agents panel, running agents, status list, working, blocked, done, idle, jump to agent, roster

**Related:** [agent-island](agent-island.md) · [agent-detection](agent-detection.md) · [cli](cli.md) · [notifications](notifications.md) · [command-palette](command-palette.md) · [canvas](canvas.md)

## What it is

A collapsible panel at the bottom of the left sidebar that lists **every agent
currently detected across all worktrees/tabs/panes**, in real time. Each row shows
the agent (Claude, Codex, …), its repository/branch context, and a **status pill**.
Click a row to jump straight to that agent's pane.

**Toggle:** `⌘⌥P` (`toggle_active_agents_panel`), the sidebar footer button, or
Command Palette → "Toggle Active Agents Panel".

## What each row shows

```
[icon]  AgentName · RepositoryName        [status pill]
        pane title or branch (secondary)
```

- **Icon** — the detected command/agent icon. Aliases such as `oh-my-pi` use
  their canonical runtime icon; unknown wrappers fall back to the agent icon,
  then a sparkle.
- **Title** — detected command/agent name + repository (repo color-coded);
  command aliases such as `omp` are shown directly. Panes Prowl launched from
  an [agent profile](agent-profiles.md) show the profile's display name
  instead (frozen at launch). With `showActiveAgentNames` off, the panel title
  shows only the repository and the agent name moves to the tooltip.
- **Subtitle** — the agent's pane title (if `showActiveAgentTabTitles`) or branch
  name. The pane title is the surface's own terminal title, falling back to the
  tab title, so agents in different splits of one tab keep distinct subtitles.
  Rapid title animation is coalesced to at most one visible update per second;
  status, session, directory, and other row changes still appear immediately.
- **Status pill** — one of:

| Status | Meaning | Look |
|--------|---------|------|
| **Working** | actively processing | orange, animated indicator |
| **Blocked** | waiting for you (a prompt) | red |
| **Done** | finished, not yet seen | blue |
| **Idle** | nothing running / seen | grey |
| **Waiting** | an agent of a Mission that waits for a different agent or for you; the tooltip has the reason | grey, or blue while you did not see its end |

The **Sort agents by** setting orders the rows (see [agent-detection](agent-detection.md)
for how the states are determined):

- **Start Time** (default) — the order in which agents were first detected.
- **Project** — one section per project, in the sidebar order (sidebar groups set the order but
  add no header). Each section has a single title with the project's name and color; its rows
  leave out the repository name. With agent names off, the subtitle (pane title or branch) moves
  up to the title line. Agents that run outside every project come last, under **Other**.
- **Status** — Blocked, then Working, then Done, then Idle; start time inside one status. Rows
  move when an agent changes state.

The keyboard navigation and the [Agent Island](agent-island.md) roster follow the same order.
The setting does not change `prowl agents`: its text output keeps its own status order, and
`--json` keeps the start-time order.
A row whose pane is bound to an active workflow run replaces its subtitle with
`in <workflow> · <role>` for the life of the run.

An agent on a remote host behind the pane's `ssh` starts its subtitle with a network
glyph and `user@host`. When the host has not confirmed the agent for 10 s, the pill keeps
the last state in grey, and "Last seen … ago" (or "Status unavailable") appears under it.
A grey **Unknown** pill means the host confirms the agent but nothing decides its state.
The tooltip, in the panel and in the island roster, gives the reason. For remote agents,
the context menu omits Copy Path, Reveal in Finder, and all session actions. See
[agent detection](agent-detection.md#remote-agents-over-ssh).

## Interactions

- **Click a row** → focuses that worktree + tab + pane and brings Prowl forward. A
  **Done** row downgrades to **Idle** once viewed in the active, visible Prowl window.
  Internal focus changes while the window is inactive do not clear the completion.
- **Right-click a row** for the context menu:
  - **Run Workflow ▸** — one entry per runnable workflow visible to the
    agent's worktree; starts it with this pane fixed as the `current` role's
    source (opening the start sheet when something needs a decision). Shown
    only when at least one runnable workflow exists. See
    [workflows](workflows.md).
  - **Mark as Read** — clears the pane's unread notifications without
    switching to it.
  - **Copy Path** / **Reveal in Finder** — the agent's working directory (or
    its owning worktree's directory when the agent hasn't reported one).
  - **Copy Session ID** — copies the local agent's native session ID to the
    clipboard. It appears as soon as Prowl identifies the session, even
    without a transcript file (for example, Amp and OpenCode sessions).
  - **Copy Session Path** / **Reveal Session in Finder** — the on-disk session
    log of the agent's native session (e.g. Claude Code's
    `~/.claude/projects/<encoded-cwd>/<session-id>.jsonl`). These two actions
    appear only when [Prowl finds the transcript file](agent-detection.md).
- **Keyboard navigation:** `⌥⌃↓` next agent, `⌥⌃↑` previous agent (wraps), in the panel's
  display order.
- **Resize** the panel by dragging its top edge (height is remembered).
- **Auto-show:** if `autoShowActiveAgentsPanel` is on and the panel is hidden, a
  newly detected agent opens it automatically.

## Empty state

When nothing is running: "New agents will appear here".

## Agents that stopped at quit

A quit of Prowl ends the agents in its panes. After the next launch, the top of the panel shows
**N agents stopped at quit**. Click it to see the three agents that started last, each with its profile,
folder, branch and start time. **Show All** lists every one of them.

- **Resume** starts one agent again in its conversation, in a new background tab. **Resume All** does this for
  each agent of the list, also for those that are not shown. An agent that cannot come back stays in the list
  with the reason, for example a question that waits in its new tab.
- Prowl does not resume an agent by itself. In a terminal, `prowl agents --gone` and `prowl agents resume` do
  the same (see [CLI](cli.md#agent-records-and---gone)).
- The number counts only agents that stopped with the last quit (or crash) and that Prowl can resume:
  agents started from a [profile](agent-profiles.md), with a known session. An idle agent counts too. An
  agent whose pane you closed, or that stopped before an earlier launch, does not count, so
  `prowl agents --gone` can list more.
- The number goes down with each resumed agent, and with each one whose Mission you close or whose coordinator you
  remove. The notice goes away at zero, or for the rest of this
  launch when you click **×**.
- If the panel is hidden, it stays hidden, and the toolbar shows the number one time for some seconds. Open the
  panel to see the notice.

The top-right button toggles **Show Agent Island**, using the same persisted setting as
Settings → Agents → Display. The top-inset icon uses the primary theme color when enabled and neutral gray when disabled.
Its tooltip names the next action. Holding Command replaces the button with the existing agent
navigation shortcut hint; customized bindings keep the existing hint-suppression behavior.

## Settings

Settings → Agents → Display:

- `autoShowActiveAgentsPanel` — pop the panel open when an agent appears.
- `showActiveAgentTabTitles` — show each agent's pane title (surface title,
  falling back to the tab title) instead of its branch.
- `activeAgentsSortOrder` — **Sort agents by**: `startTime` (default), `project`, or
  `status`.
- `showActiveAgentNames` — show the agent name before the repository name (on by
  default). Turn it off to keep narrow rows on the repository; Agent Island rows
  keep the name.
- `showActiveAgentStatusInShelf` — show detected agent status markers on Shelf
  tab icons.
- Panel height and hidden/shown state are persisted automatically.
- [Agent Island](agent-island.md) projects this same roster at the top of a selected display;
  its state counts and Blocked/Done callouts do not introduce separate state or read logic.

## Relationship to other features

- **Agent detection** ([agent-detection](agent-detection.md)) feeds this panel.
- **CLI** ([cli](cli.md)) exposes the same roster through `prowl agents` and
  `prowl agents --json`. The command is read-only; text output shows a current
  `pN` pane handle, while JSON keeps the canonical `pane.id`. Use either with
  `prowl focus --pane`, `prowl read --pane`, or `prowl send --pane` for
  follow-up actions.
- **Notifications** ([notifications](notifications.md)) are driven by a separate
  signal — terminal bell / OSC desktop notifications and command-finished
  events — which usually coincides with, but is not the same as, a detected finish.
- **Canvas** ([canvas](canvas.md)) is the spatial counterpart — cards light up on
  that same notification/unread signal, not on the detected status itself.
- **Shelf** ([shelf](shelf.md)) mirrors detected agents as status markers on
  each owning tab icon; clicking a marked tab uses the same jump-to-agent behavior
  as clicking a panel row. This can be turned off with
  `showActiveAgentStatusInShelf`.

## Gotchas for agents

- "Blocked" is the actionable state — it means an agent is **waiting on a human**
  (a permission/confirmation prompt). Surface these first.
- This panel reflects **detected** agents; detection is best-effort (see
  [agent-detection](agent-detection.md)). For the same detected roster in
  automation, use [`prowl agents --json`](cli.md). For an all-pane inventory,
  including non-agent shells, use [`prowl list --json`](cli.md).
