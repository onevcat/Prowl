# B1b — Mission boundaries

The table "Who can speak to whom" of the [plan](000-plan.md#channels-and-delivery) is now code. It
applies when the caller or the target of a command is a member of a Mission. With no member on either
side, each command works as before.

## Shape

- `MissionSpeakerPolicy` is the table: a pure function of the action, the caller, and the target.
- `MissionCommandGuard` finds the caller and the targets of a command. `CLICommandRouter` asks it one
  time, before the handler. Thus no handler has a check of its own, and the switch over the commands
  has no default: a new command must state what it does to a Mission.
- A refusal is `MISSION_BOUNDARY`. The [targeting contract](../013-prowl-cli/contracts/targeting.md#mission-boundaries)
  lists the commands.

## Who the caller is

1. The connection of Remote Mirror is the person. It has its own origin in `CLICommandContext`. Before,
   it looked the same as a socket caller whose process Prowl could not read.
2. The current pane of a member speaks for the member, also after its agent stopped. When the member
   starts again in a new pane, the earlier pane has its limits and none of its authority.
3. A pane that an agent made speaks for that agent. When that agent is a member, the pane has its limits
   and none of its authority: each checked command is refused there. A shell of another agent starts no
   Mission and settles no brief for the person. An agent that a member starts in such
   a pane does not get out of the limits of the member. Other agents do not reach such a pane.
4. The agent that started a member does not own the pane of the member: it uses `mission dismiss`, not `prowl close`.
5. Another pane with an agent speaks for that agent. A pane with none is the person.
6. Each other caller is unknown. It is not the person, and it does not reach a member.

The maker of a pane is set when the pane is made and stays for the life of the pane
(`GhosttySurfaceView.maker`). It is not stored: after a restart a pane has a new ID, and the agents of
the earlier process are gone.

The Mission records of [B1a](029-b1a-mission-core.md) say which pane is a member. With the switch for
Missions off, Prowl does not read them, because no Mission can start in that process.

If the Mission records cannot be read, Prowl refuses the checked commands and does not guess. Remote
Mirror and the commands with no check continue to work. A pane that a command makes in that time does
not count as a pane of the person.

## The member token

Each launch of a member gives its agent `PROWL_MEMBER_TOKEN`, in the environment of the agent only: the shell of the
pane does not have it. The app reads it from the process that opened the socket connection. A command does not send it.

- The process tree has priority. The token counts only when the tree shows no pane, for example for a tool that the
  runtime started in a detached process. Thus a token in the pane of another member changes nothing.
- A process below the shared Codex daemon has the environment of the daemon, so its token does not count.
- The token names a launch, not a member. The token of an earlier launch leads to the earlier pane, which has no
  authority. When that pane is closed, the caller is unknown.

A Codex member must run with no shared daemon. A member launch waits up to 5 seconds for the version of Codex (an
ordinary launch waits 1 second), and stops with an error when Prowl cannot add `--no-daemon`.

## Workflows

- A member runs a workflow only with its current pane as the source. A role is a new pane, or a pane that the member made.
- A role pane has the limits of the member that started the run, and none of its authority. It uses `workflow deliver`
  and `workflow read` for its own step.
- A manual delivery (`--run --step`) for a run of a member is only for the person or for the pane of the role.
- The person and the member that started a run cancel it. Other agents do not.
- Each role pane that a member opens takes a place in its Mission before the launch, also with Relaunch Role. The place
  counts for the limit of 20 live panes. A failed launch gives it back and closes the pane without undo. At the limit,
  the step stops for the person with `launch_failed`. The record of the pane has the run, the role and the member
  (`MissionWorkflowPane`), so a run leads back to its Mission.
- The place ends when the pane closes or its agent ends, not when the run ends: the agent can still work. `mission status`
  lists these panes (`workflow_panes`), and each error at the limit names that command.
- When the person starts the run, the role panes are panes of the person and take no place.

## Folder trust

`mission start` answers with a warning for each Profile of the team that can stop at the folder trust question of its
runtime. `FolderTrustCheck` reads the settings of the runtime ([data](007-a9-folder-trust.md)). The team starts in each case, because
the person can answer in the pane.

## Acceptance

The scenario [`boundaries`](../../App/Tests/Fixtures/Coordination/README.md#missions) has the cases of the slice that a
stub agent can make. Unit tests have the others: the phone and `agents.input` (`MissionCommandGuardTests`), and the member
tokens (`CallerPaneResolverTests`).

## Decisions

- **A member types only into shells that it made.** A command in a shell of the person runs as the person.
- **A member does not use `agents resume`.** The new pane would be outside the limits of its Mission.
- **The person can settle a task from a Prowl pane.** An answer to a Needs You item, an approval, and the
  answer after a third return have no CLI command. They are only in the app and on the phone.
- **`agents dispatch-abandon`** keeps its rule of today. B2 changes it for Missions.

## Limits

- Agents outside Missions are not restricted between themselves. Such an agent can still type a `prowl`
  command into a shell pane of the person, and that command runs as the person.
- The policy prevents wrong use. It is not a security boundary against a process that attacks the app.
