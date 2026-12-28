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
4. Another pane with an agent speaks for that agent. A pane with none is the person.
5. Each other caller is unknown. It is not the person, and it does not reach a member.

The maker of a pane is set when the pane is made and stays for the life of the pane
(`GhosttySurfaceView.maker`). It is not stored: after a restart a pane has a new ID, and the agents of
the earlier process are gone.

The Mission records of [B1a](029-b1a-mission-core.md) say which pane is a member. With the switch for
Missions off, Prowl does not read them, because no Mission can start in that process.

If the Mission records cannot be read, Prowl refuses the checked commands and does not guess. Remote
Mirror and the commands with no check continue to work. A pane that a command makes in that time does
not count as a pane of the person.

## Decisions

- **A member types only into shells that it made.** A command in a shell of the person runs as the person.
- **A member does not use `agents resume`.** The new pane would be outside the limits of its Mission.
- **The person can settle a task from a Prowl pane.** An answer to a Needs You item, an approval, and the
  answer after a third return have no CLI command. They are only in the app and on the phone.
- **`agents dispatch-abandon`** works on a task of a Mission only for its giver and the person since [B2](032-reports-and-needs-you.md).

## Limits

- Agents outside Missions are not restricted between themselves. Such an agent can still type a `prowl`
  command into a shell pane of the person, and that command runs as the person.
- The policy prevents wrong use. It is not a security boundary against a process that attacks the app.
