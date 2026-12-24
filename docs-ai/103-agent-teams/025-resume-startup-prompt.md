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
