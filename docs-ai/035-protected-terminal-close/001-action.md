# 035 — Protected Terminal Close: Action Log

## Timeline

| Date | Change | Ref |
| --- | --- | --- |
| 2026-05-25 | Confirmation policy + wiring for pane, tab, and tab-batch closes; run-script tab replacement and dead-process closes skip the prompt; policy unit tests | PR #345 (fork issue #341) |
| 2026-06-07 | Confirmation flow moved into `WorktreeTerminalState+Surfaces.swift` during the large-file split; mode/target enums widened from `private` to internal | PR #403 |
| 2026-06-07 | CLI tab/pane close commands route through the same confirmation; `--force` maps to `.skip` | PR #405 |
| 2026-12-20 | CLI closes suspend for the confirmation instead of running the alert in place, which froze the main queue (Remote Mirror, every other CLI request) until the answer; see "Callers that are main-actor jobs" | PR #1249 (issue #1247) |

## Outcome & current state (as of 2026-07-12)

- `supacode/Features/Terminal/Models/TerminalCloseConfirmationPolicy.swift` —
  `TerminalCloseProtectionCandidate`, `TerminalCloseProtectionReason`
  (`agentActive` / `longRunningCommand`), `TerminalCloseConfirmationDecision`,
  and the pure `decision(for:threshold:)` with
  `longRunningCommandThreshold = 10` seconds. Agent panes are protected while
  `agentDisplayState` is `.working` / `.blocked` / `.done`; `.idle` (and
  agent-less panes under the threshold) are not.
- `supacode/Features/Terminal/Models/WorktreeTerminalState.swift` — declares
  `TerminalCloseConfirmationMode` (`.prompt(target)` / `.skip`) and
  `TerminalCloseConfirmationTarget` (`.pane` / `.tab` / `.tabs(count:)` with
  alert copy); `closeTab(_:confirmation:)` guards on the confirmation, and
  `closeOtherTabs` / `closeTabsToRight` / `closeAllTabs` confirm once with
  `.prompt(.tabs(count:))` then close each tab with `.skip`. Run-script tab
  replacement (`runScript` / `stopRunScript`) closes with `.skip`.
- `supacode/Features/Terminal/Models/WorktreeTerminalState+Surfaces.swift` —
  `confirmCloseIfNeeded(tabIds:/surfaceIDs:mode:)`,
  `closeProtectionCandidates(surfaceIDs:)`, the `NSAlert`-based
  `presentCloseConfirmation` (synchronous `runModal`), and
  `closeConfirmationMessage(for:)`. `closeSurface(id:confirmation:)` defaults
  to `.prompt(.pane)`; `handleCloseRequest(for:processAlive:)` prompts only
  when the process is alive. `updateRunningState(for:)` maintains
  `surfaceRunningStartedAtById` from each surface's Ghostty progress state.
- Agent signal: `surfaceAgentStates: [UUID: PaneAgentState]`
  (`supacode/Domain/AgentDetection/PaneAgentState.swift`); `displayState`
  maps raw `idle` to `.done` while `seen == false`, so "unseen result"
  protection ends exactly when the pane is viewed
  (see [030-agent-status-detection](../030-agent-status-detection/000-plan.md)).
- CLI integration: the `closeTab` / `closePane` handlers in
  `supacode/App/supacodeApp.swift` pass `force ? .skip : .prompt(...)`, so
  `prowl close-tab` / `close-pane` hit the same GUI prompt unless `--force`
  is given — documented in `docs/components/cli.md`.
- Tests: `supacodeTests/TerminalCloseConfirmationPolicyTests.swift` — four
  Swift Testing cases covering working/blocked/done protection, idle
  exemption, the 10 s threshold boundary, and pane counting across a tab.

## Callers that are main-actor jobs (2026-12-20)

The main dispatch queue does not drain re-entrantly. `NSAlert.runModal()` called
in place by a main-actor job (a `Task`, a TCA effect, the CLI socket's route
task) spins its modal run loop inside the queue's current drain, so no other
main-queue block or main-actor job runs until the user answers. Run loop sources
and timers still fire, which is why a click on a tab's close button never showed
the problem. For a CLI close this froze Remote Mirror's listener (it starts on
`.main`) and every other CLI request for as long as the prompt stayed open.

- `TerminalCloseConfirmationAlert` (`App/Sources/Features/Terminal/Models/`)
  owns the alert. `confirm(_:)` runs it in place, for callers AppKit invoked from
  the run loop. `confirmOutsideMainQueue(_:)` is for main-actor jobs: it enters
  the alert from a run loop block (`MainRunLoopBlock`) and suspends the caller.
- `WorktreeTerminalState.closeSurfaceSuspendingForConfirmation(id:confirmation:)`
  and `closeTabSuspendingForConfirmation(_:confirmation:)` are the closes for
  such callers; the CLI close providers in `ProwlApp.swift` use them. The main
  actor keeps running during the prompt, so both check the target again after
  the answer and return `false` when it is gone. The tab close also returns
  `false` when the tab's panes are not the ones it asked about: a pane split
  off during the prompt must not close with an answer given before it existed.
- `TerminalCloseConfirmationGate.runSuspending(_:)` holds the gate across the
  suspension: a second protected close during the prompt is still cancelled.
- Menu items and palette commands also arrive as main-actor jobs: a TCA effect sends
  them to the terminal, some of them through a Ghostty action (`close_surface`,
  `close_tab`). `closeFocusedTab()`, `handleCloseRequest(for:processAlive:)` and the
  `onCloseTab` callback thus suspend too: a close that needs no prompt is immediate,
  and a prompt runs in a task of its own (`requestClose(of:as:)` for tabs). The request
  returns before the answer. This also keeps the prompt out of the Ghostty call that
  started it. (2026-12-29)
- Still in place: the tab bar, its context menu, Canvas and Shelf. AppKit invokes these
  from the run loop, so their prompt does not freeze the main queue.
- Tests: `MainRunLoopBlockTests` (the mechanism, with a guard test that shows the
  starvation), `TerminalCloseConfirmationGateTests` (gate across a suspension,
  cancel / confirm / target gone, requests from a menu item or Ghostty).

## Deviations from plan

None known. PR #345's structure survived intact; PR #403 only relocated the
confirmation helpers from `WorktreeTerminalState.swift` into the `+Surfaces`
extension file, and PR #405 extended the existing mode parameter to CLI
callers rather than adding a parallel path.

## Open questions

- `closeConfirmationMessage(for:)` hardcodes "at least 10 seconds" in the
  alert text while the policy's threshold is a parameter (defaulted to the
  same constant). If the threshold were ever tuned, the copy would silently
  drift. Cosmetic only today since all call sites use the default.
