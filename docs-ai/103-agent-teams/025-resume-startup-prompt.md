# A6a follow-up — Resume an agent that stops at a startup prompt

The rehearsal of the release 1 acceptance (2026-12-24, real agents in an isolated app) quit the app with
two open tasks and resumed both workers. Claude Code came back in one second. The resume of Codex
timed out two times: Codex 0.179.0 stopped at "Update available" and did not open the session, so it
did not report the session ID that `prowl agents resume` waits for.

## Part 1: do not check for updates on a Codex resume

A resume has no person at the pane. A prompt that only an answer can close must not come before the
session. Prowl adds `-c check_for_update_on_startup=false` to `codex resume`.

- Only a resume gets the option. In a new launch, the person selected the Profile and sees the pane,
  and the prompt is how Codex tells the person about a new version.
- The option comes before the arguments of the Profile. Codex uses the last value of a key, so
  `-c check_for_update_on_startup=true` in a Profile brings the prompt back. A value in
  `config.toml` does not: an option on the command line wins.
- The option applies to one process. Prowl does not change `config.toml` or the version that the
  person dismissed.

The Codex configuration reference gives this text for the key: "Check for Codex updates on startup
(set to false only when updates are centrally managed)."
([Config Reference](https://learn.chatgpt.com/docs/config-file/config-reference), read on 2026-12-24.) The
updates here are not centrally managed, so this is a limited exception for a resume in the background. A
normal launch still checks as the configuration of the person says. A person who only resumes old sessions
can get the notice late.

Checks with the real Codex 0.179.0 in a private `CODEX_HOME` that knows version 0.180.0:

| Command | Update prompt |
| --- | --- |
| `codex` | yes |
| `codex -c check_for_update_on_startup=false` | no |
| `codex resume <id>` | yes |
| `codex resume -c check_for_update_on_startup=false <id>` | no |
| the same, with `check_for_update_on_startup = true` in `config.toml` | no |
| `codex resume` with `false`, then `true` | yes |
| `codex resume` with `true`, then `false` | no |

The real check ran on 2026-12-24 in an isolated Debug app with Codex 0.179.0, `gpt-6-luna` and a pending
update to 0.180.0. The first launch showed the update prompt. Then `prowl agents resume` ran one second
after the pane closed (8.9 s), and again after a quit and reopen of the app (3.1 s). No resume showed the
prompt, nobody pressed a key, and Codex knew the word that it had learned before.

## Part 2: a resume that timed out keeps its pane

Part 1 removes one prompt. A runtime can stop at another one: a question about folder trust, a login, a
notice in a later version. Before this part, the command timed out and Prowl forgot the launch. The pane
stayed open. When the person answered the prompt, the agent came back in its session with no agent
ID, no inbox and no tasks. A second `prowl agents resume` opened a second process on the session.

Now only the command ends at the timeout. The launch keeps the record until its pane hosts the agent, or
cannot host it any more. This is a **waiting resume**.

### Rules

1. **One process.** For one session, Prowl has at most one process that it started. While a resume waits,
   no call opens another pane. When a waiting resume ends without the agent, the next resume waits until
   the process of the closed pane exits, as it does for any other agent that ended.
2. **Only the session of the record.** A waiting resume accepts only the session ID in the record, from the
   same evidence as before (the detector for the runtime of the record with `exact` confidence, or the
   managed hook of the launch). If the person starts another conversation in the pane, the record stays gone.
3. **In memory only.** The database does not know about a waiting resume: the record is `gone` until the
   pane hosts the agent. After a restart of the app, the agent is in `agents --gone` and resumes as usual.
4. **A suspended process is still refused** ([024](024-suspended-agent.md)). If the process in the waiting pane
   is suspended, a resume does not wait for it: it returns `live` with the PID and opens no pane. The refusal
   wins over the wait. When Prowl sees that the agent left the foreground, the waiting resume ends, so `fg`
   does not give the agent ID back later.
5. **Each caller gets the same behavior.** While a resume waits, a call for the same agent from any pane waits
   for the same pane with its own `--timeout`. All calls return the same pane. They share the
   attempts to move the interrupted tasks. Before the pane is open (the
   old process still ends), a second call is refused with `resuming`, as before.

### When a wait ends

| What happens in the pane | Result |
| --- | --- |
| It reports the session of the record | The record is live there. Its interrupted tasks and its inbox follow, also when no command waits. |
| The person closes it | The record stays gone. The next resume waits for the process to exit, then opens a new pane. |
| The agent exits and the pane stays | As for a closed pane. |
| Nothing | The resume waits. There is no limit: a person can be away for days. |

The way out is in the message of the timeout: run the same command to continue to wait, or close the pane to
give up. The timeout stays a failure (`AGENT_RESUME_FAILED`, cause `timeout`), because the agent is not back.

A late agent joins with the actor of the call that opened the pane. A waiting record normally appears
in `agents --gone`. If Prowl can verify that the waiting process is suspended, [the suspended list](027-recovery-counts.md)
shows its ID and PID instead.

### Limits

- Prowl learns the process of a pane from the detector or from the hook. If a person closes the pane before the
  first look of the detector, Prowl does not know the process and cannot wait for its exit.
- If the agent ends before the detector sees it for the first time, the pane shows only a shell and the resume
  still waits. Close the pane to give up.
- The detector looks for a session less often while a pane has none, up to 15 seconds apart. So the agent can
  come back some seconds after the person answers the prompt. The real checks took 2 to 18 seconds.

### Real checks

They ran on 2026-12-24 in an isolated Debug app with Codex 0.179.0, `gpt-6-luna` and a pending update. The
Profile had `-c check_for_update_on_startup=true`, which brings the prompt back on a resume.

- A resume timed out at the prompt. Two more calls waited at the same time. After `esc`, both returned the pane of
  the first call. The agent ID and the session were the same, and Codex knew its word. One process ran.
- An agent had an open task when its pane closed. Its resume timed out and no call waited. After `esc` the record
  became live, the task moved, and Codex got it again and finished it.
- A closed waiting pane led to a new pane in the next resume, with one process.
- After a quit of the app during the wait, `agents --gone` had the agent and a resume opened a new pane.
- `ctrl-z` at the prompt led to a `live` refusal with the PID in less than 0.1 seconds, two times. After `fg`,
  a resume was still refused until the pane closed.

The `resume` scenario of the acceptance pack has the same path with a stub that stops at a prompt.
