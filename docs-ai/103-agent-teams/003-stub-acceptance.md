# 103.003 — T1: Stub agent and acceptance runner

## Context

A test of delivery must pass through the terminal. A fake socket reply cannot show that
a paste arrived before Enter or that the process which sent a receipt owned the pane.

## Change

The Debug runtime has its own process name, OSC 7501 producer, composer reader and
Agent Profile. The profile registers the managed hook channel. The stub calls the bundled
CLI with the token and socket of this launch. The app still checks the process generation,
launch directory, native event and session. The stub removes the pane and thread environment
variables from its CLI children.

The initial probe used an executable in a shell pane. The roster reported the permission
prompt with reason `osc.blocked.permission` and delegated the screen. The child CLI
identified the same pane through `list`. The `delivery-states` test adds a second pane
and a profile launch. The worker sends its receipt while the other pane has focus.

The runner checks the reason for each refusal after the local edit guard expires. A
refusal on the edit guard alone would let a broken draft reader pass. The stub records
the input bytes before it interprets them. The runner checks those bytes and the screen.

Foundation can resolve `NSTemporaryDirectory()` to the shared per-user location even
when the app has a private `TMPDIR`. The Debug data directory now holds the four Ghostty
override files for an isolated instance. The runner checks the terminal program override
at launch. The macOS preferences service can still use the user's preferences for the
bundle ID. A private app copy with a new ID keeps the last focused worktree of the
developer out of the test and the test selection out of the developer's app.

The runner has its own launch recipe and does not use `ProwlInstance` from
`scripts/measure-interaction-counts.py`: it also isolates the bundle ID, the preferences,
the Metal cache and the Ghostty override files.

Settings does not offer the stub runtime. The everyday Debug app can share `~/.prowl` with
Release, and Release cannot read a settings file with a stub profile. The runner adds the
profile with `prowl profiles add --runtime prowl-stub`.

## Refs

- [Acceptance manual](acceptance.md)
- [Delivery plan](slices.md#t1--stub-agent-and-the-acceptance-runner)
- [Program status](../079-program-status-osc-7501/000-plan.md)
- [Composer adapters](../090-agent-composer-adapters/000-plan.md)
