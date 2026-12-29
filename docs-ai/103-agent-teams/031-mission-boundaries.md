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

## A process that left the process tree

A command such as `( cmd & )` gives a process a new parent, `launchd`. The process tree then shows no pane. Prowl
looks in this order when the connection opens:

1. **The process tree** of the caller.
2. **The session of the caller.** A process keeps its session when its parent ends. The leader of the session of a shell
   is the login process of its pane, so the process tree of the leader shows the pane. The leader must be alive and
   must not be younger than the caller. The caller is then in that pane, with the same rights and limits as a command in the tree.
3. **The member token**, for the limits only.

Steps 2 and 3 follow the switch for Missions. With the switch on, step 2 also applies to a pane that is in no Mission: a
detached command belongs to the pane that it came from. With the switch off, a detached process has no pane, as before.
The rule for the shared Codex daemon applies to the process tree and to the session.

## The member token

Each launch of a member gives its agent `PROWL_MEMBER_TOKEN`, in the environment of the agent only: the shell of the
pane does not have it. The app reads it from the process that opened the socket connection. A command does not send it.

- **The token gives the limits of a member and none of its authority.** Each process of the same user can read the
  environment of an agent (`ps eww`). Thus a member could take the token of its lead. A caller with only a token
  is no pane: it does not read an inbox, speak, answer, deliver a step, or settle a task, and no record names the member as
  the actor.
- The token counts only when the tree and the session show no pane. That is a tool in a new session whose
  parent ended. Such a tool cannot speak for its member; the member runs the command itself.
- A process below the shared Codex daemon has the environment of the daemon, so its token does not count.
- The token names a launch, not a member. When the pane of that launch is closed, the caller is unknown.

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
  (`MissionWorkflowPane`), so a run leads back to its Mission. The record is valid only while the app runs: each start
  of the app removes these records, so a new version never reads the format of an old one.
- The place ends when the pane closes or its agent ends, even after an ordinary run ends. A gate closes its own
  role panes when it ends (041). `mission status` lists open panes (`workflow_panes`).
  Each error at the limit names that command.
- When the person starts the run, the role panes are panes of the person and take no place.

## Folder trust

`mission start` answers with a warning for each Profile of the team that can stop at the folder trust question of its
runtime. `FolderTrustCheck` reads the settings of the runtime ([data](007-a9-folder-trust.md)). The team starts in each case, because
the person can answer in the pane.

## Acceptance

The scenario [`boundaries`](../../App/Tests/Fixtures/Coordination/README.md#missions) has the cases of the slice that a
stub agent can make. Unit tests have the others: the phone and `agents.input` (`MissionCommandGuardTests`), and the member
tokens (`CallerPaneResolverTests`).

**A change to the identity of a caller needs a check in real panes.** The `login` process of a pane runs as root, and the
first version could not read its start time. The step for the session then found no pane, and all unit tests passed, because
their process data was not real. Make the check in a private copy of the app: a detached command with no token, and a
command with the token of a different member, detached and in a new session.

## Decisions

- **A member types only into shells that it made.** A command in a shell of the person runs as the person.
- **A member does not use `agents resume`.** The new pane would be outside the limits of its Mission.
- **The person can settle a task from a Prowl pane.** An answer to a Needs You item, an approval, and the
  answer after a third return have no CLI command. They are only in the app and on the phone.
- **`agents dispatch-abandon`** works on a task of a Mission only for its giver and the person since [B2](032-reports-and-needs-you.md).

## Limits

- Agents outside Missions are not restricted between themselves. Such an agent can still type a `prowl`
  command into a shell pane of the person, and that command runs as the person.
- **A process in a new session whose parent ended cannot speak for its agent.** These correct uses have this limit:
  - a daemon that a tool of the agent started (`setsid`, a `tmux` server and its shells), and each command from it;
  - a command that stays in the background (`nohup cmd &`) after the shell of the tool ended, when the runtime of the agent
    gives that shell its own session.

  With the token, the process has the limits of the member, and the refusal says that the agent must run the command.
- **A member can act as the person in this way.** It starts a process in a new session (`setsid`), whose parent ends, and
  removes the token from its environment. That process is an unknown caller, as a command from a different terminal app
  is. An unknown caller does not reach a member, but it can type into a shell pane of the person. A command that it types
  there runs as the person, for example `prowl message <lead>` or `prowl task read <brief>`. The check in real panes
  did this from the shell of a member and from its agent process.
- A pane that an unknown caller makes counts as a pane of the person.
- The policy prevents wrong use. It is not a security boundary against a process that attacks the app.
