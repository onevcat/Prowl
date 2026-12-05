# 099.004 — B1: `profiles runtimes`, `profiles add`, `profiles update`

## Context

Slice B1 of [000-plan.md](000-plan.md): the public CLI commands that create an Agent Profile
and change its basic fields. Remote Mirror reaches them through the same router in C1. The
write layer of A1 ([003](003-a1-profile-write-layer.md)) stores the result.

## Change

- **Wire** (`Shared/Sources/ProwlCLIShared`): three `Command` cases, `profilesRuntimes`,
  `profilesAdd` and `profilesUpdate`, with the wire names `profiles.runtimes`, `profiles.add`
  and `profiles.update`. One case for each leaf, as `agents` does, so a response says which
  command it answers and `MirrorCommandRequest.Command` can use the same case names (C1).
  Inputs `ProfilesAddInput` and `ProfilesUpdateInput` use snake_case keys. Payloads:
  `ProfilesRuntimesCommandPayload`, `ProfilesWriteCommandPayload`, and four new fields on the
  `profiles list` item (`revision`, `execution_mode`, `effective_execution_mode`,
  `has_advanced`). Error codes `PROFILE_CONFLICT` and `UNRESTRICTED_NEEDS_CONFIRMATION`.
- **Revision** (`AgentProfileRevisionSigner`): HMAC-SHA256 of the stored Profile (JSON with
  sorted keys) with a key made when the handler is made, once for each launch.
- **Handler** (`ProfilesCommandHandler`): serves the four commands. A write tests the
  revision, builds the Profile, applies the Unrestricted rule and stores through the write
  layer, all inside one `withLock` of `@Shared(.userGlobalSettings)`. `profiles runtimes`
  awaits `AgentRuntimeAvailabilityProbe.refresh()` first.
- **CLI** (`ProfilesCommand.swift`, `OutputRenderer`): the three leaves and their text output.
- **Contracts and manual**: `cli-output-schema.json`, `contracts/profiles.md`, `input.md`,
  `schema.md`, `docs/components/cli.md`, `docs/components/agent-profiles.md`, the `prowl-cli`
  skill.

## Decisions in this slice

- **The Unrestricted rule is in the command, not in the Mirror Host.** The plan says "the
  Host computes the effective mode". The command is the one place that both the local CLI and
  a remote request pass, so a script gets the same protection and C1 adds no second copy. The
  CLI flag is `--confirm-unrestricted`.
- **The rule applies to every write of a Profile that runs unrestricted**, also one that
  changes only the name. This is the plan's rule as written ("the Profile that a request would
  store"). The Mac editor asks only when the mode becomes unrestricted; a remote caller does
  not see Extra Arguments, so it confirms each time.
- **`source_revision` is required with `duplicate_of`**, also from the local CLI. One rule for
  every caller keeps the confirmation tied to the version the caller saw.
- **A duplicate is enabled** and named `<source name> Copy` when the request has no name.
- **`update` with an empty `model` or `reasoning_effort` clears the field.** An absent field
  is unchanged.
- **A field that the runtime does not have is refused** (`INVALID_ARGUMENT`), as the Mac
  editor does not show it. `standard` is accepted for every runtime.
- **Text limits.** `name`, `model` and `reasoning_effort`: at most 256 UTF-8 bytes, no control
  characters. These values go to the command line of the agent.
- **The new `profiles list` fields are optional in the schema.** The handler always writes
  them. A response without them stays valid, so earlier fixtures and an older Host read by a
  newer client need no change.
- **`profiles runtimes` returns every runtime in a fixed order.** "Installed first" is a
  display rule of the client.
- **A write that cannot be saved fails** (from review). A write changes the shared value
  first and the settings file next. When the file cannot be written, the handler takes the
  change out of the shared value again and answers `PROFILES_FAILED`. Without this the caller
  would get a success that is gone after a restart, and a repeat of an `add` would find its
  ID in memory and report the Profile as stored.
- **A repeat and a refused request write no file** (from review). `withLock` of Swift Sharing
  saves the whole value when its body returns, also when the body changed nothing. The known
  ID is therefore read before the `withLock`, and every refusal throws out of it. A repeat
  must not replace an edit that the person made to the settings file after the first add.

## Verification

- App: `CLIProfilesWriteCommandHandlerTests` (list fields, revision, runtimes, add, repeat,
  duplicate, conflict, Unrestricted for both causes, refused input, update, a write that
  shows in an open editor, and a settings file that cannot be written), `CLICommandRouterTests`.
- CLI: `ProfilesCommandParsingTests` (leaves, inputs, wire form), `ProfilesSchemaTests`,
  three socket round trips in `ProwlCLIIntegrationTests`.

## Refs

PR: #1197 (stacked on #1195).
