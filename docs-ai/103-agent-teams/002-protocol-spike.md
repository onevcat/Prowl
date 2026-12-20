# 103.002 — Protocol spike

## Context

Before the plan was final, one real Mission ran with a stand-in for the commands of the plan.
The aim was to find gaps in the protocol with real agents and a real task, before a line of
product code. The task was the first slice of [slices.md](slices.md), now A1a and A1b:
`prowl worktree create` and `prowl worktree archive`.

## Setup

- **Stand-in.** One script outside the repository gave the commands `assign`, `task
  read|done|accept|return`, `message`, `inbox`, `report`, and `reply`. State was a JSON file
  with a lock. A loop (the "postman") started members with `prowl create tab --profile`, typed
  one `[Prowl]` line for each item with `prowl send`, and ran the review gate with
  `prowl workflow run prowl.review-loop`. The script is not a part of the product and is not
  kept.
- **Team (ad hoc).** Parent: a coordinator agent in a different project. Lead: a Claude Code
  profile. Developer: a Claude Code profile, started on demand by the first assignment.
  Reviewer: a Pi profile, started by the gate.
- **Charters.** Each member got one page: its seat, six commands, and the rules "act only on
  what you read by ID" and "end your turn after you assign or submit". No member had a skill
  for the protocol.
- **Worktree.** A new worktree of this repository, made with `git worktree add`.

## Timeline (2026-12-20, local time)

| Time | Event |
| --- | --- |
| 16:14 | Mission started. The lead was live after 18 s. |
| 16:17 | Parent gave T1 (both commands). Delivered in 1 s, read in 2 s. |
| 16:19 | Lead assigned T2 (`create` only) and ended its turn. The developer started in 16 s. |
| 16:27 | Developer asked a scope question. Lead read it in 2 s and answered 12 s after the question. The answer reached the developer while it worked; it read the answer 33 s later. |
| 17:20 | Developer submitted T2. The gate started Review Loop. |
| 17:22 | The reviewer stopped on the folder trust prompt of its runtime. The run went to "needs attention". The person saw it in Active Agents and answered. |
| 18:04 | Gate ended: "not clean after 2 rounds". Lead read the code and accepted T2, then assigned T3 (`archive`). |
| 19:02 | Developer reported a fact that did not agree with the task. Lead answered 10 s after the message. |
| 19:13 | Developer submitted T3. The gate started. |
| 19:27 | In review round 1, the developer asked the lead a scope question. The lead answered 13 s after the question, with three new requirements. **The stand-in held this answer because the pane was in a gate.** |
| 19:36 | Gate ended: "needs user decision" (the question to the lead, "no answer yet"). The held answer arrived 4 s later. |
| 19:37 | Lead accepted T3 and sent the `result` report. The developer worked on the three requirements at that time. |
| 19:38 | Parent checked the branch: four files were not committed, and the report said "the working tree is clean". Parent returned T1. The lead assigned T4 (the open work) 20 s later. |
| 19:49 | Developer submitted T4. The gate ended at 19:59: "clean after 2 rounds". |
| 19:59 | Lead accepted T4 and sent the second `result` report. Parent checked the branch (clean, nine commits), ran the CLI unit tests on the head commit (490 tests passed), and accepted T1. |

Numbers to the first `result` report: 3 h 23 min; 15 items; 6 wakes of the lead; 0 polls; 0
questions to the person; 1 action of the person (the trust prompt). Delivery took 1–4 s. An
idle agent read an item in 2 s, a working agent in 7–33 s. The return added 21 minutes: the
Mission ended after 3 h 46 min with 22 items and three gate runs.

## What worked

- **Push, then pull.** Each agent ended its turn and was woken by one line. No agent polled
  or blocked. The lead was idle for 97 minutes and then for 57 minutes, with no turn and no cost.
- **Delivery to a working agent.** Four items reached a working Claude Code agent. It read
  each one 7–33 s after the delivery and continued its work.
- **A charter card is sufficient.** Both members followed the protocol for more than three
  hours with one page of text and no skill.
- **Questions stop at the correct level.** The developer asked three scope questions. The
  lead answered each one in less than 15 s. No question reached the parent.
- **A workflow as a gate.** Review Loop ran two times inside the Mission with no change to
  the workflow. It found real defects in both tasks.
- **Return.** A returned result gave a new task in 20 s, with the reason of the parent.

## Findings and changes

| # | Observation | Change | Where |
| --- | --- | --- | --- |
| 1 | `prowl list` shows only worktrees that have a pane. A worktree that an agent made is not visible until it has a tab. | `prowl worktree list`. | A1c |
| 2 | A launch with a prompt always makes a dispatch record and its completion rule. A member that only gets its charter had to "complete" a task that is not one. | A member launch gives the charter and makes no task. | B1a |
| 3 | A lead that assigned work and ended its turn showed as **Done (unread)** in Active Agents for hours. | The roll-up state "waiting"; no Done mark for a turn that a delivery started. | B5, B8 |
| 4 | The developer ended a turn two times while a shell job of its own ran in the background. | The "turn ended with no receipt" nudge waits while the agent has open background work. | A5c |
| 5 | The reviewer stopped on a folder trust prompt in the new worktree. Nothing told the lead or the parent. The person found it by chance. | A profile option for folder trust; a check before the start; a blocked pane that the Mission started makes the Mission "needs you" and sends one notice to the lead. | A9, B1b, B4a |
| 6 | **The stand-in held items for a pane that was in a gate.** The answer of the lead waited 9 minutes. The workflow ended with "needs user decision … no answer yet", and the answer arrived after the end. | A gate does not hold items. The only reasons to hold are a prompt and a draft of the person. | Plan, C3a |
| 7 | **The lead accepted a task and sent the result while the member worked on a request of the lead.** The request was a message, so no structure knew of it. | A request for work is a task, not a message; the guide and the charter card say so. Prowl refuses a `result` report while a member of the Mission works or has an item that it did not read, unless forced. | B1a, B2, C4 |
| 8 | **The report said "the working tree is clean". It was not.** The lead copied the sentence from an earlier summary. | Prowl adds facts to each submission that it can measure: the head commit, the count of files with changes, the members that work. The adjudicator reads facts, not a statement. | A4c, B2 |
| 9 | The stand-in gave the lead only "the run completed". The verdicts were "not clean" and "needs user decision". | The notice of a gate has the verdict in its headline and a link to the final summary of the workflow. | C3b |
| 10 | "Needs user decision" of a workflow means "the main role cannot decide". In a Mission, the party above the member is the lead. The lead had the answer in 13 s. | This verdict goes to the lead as a question. The lead answers, or sends it up as a `question` report. Only the root reaches Needs You. This replaces the first rule of the plan. | Plan, C3b |
| 11 | The submission report is written before the gate. The gate changed the code two times. The report that the lead adjudicates is then old. | After a gate, the submission shows the summary of the gate first and the report of the member second. | C3b |
| 12 | "T2 accepted" woke an idle developer for a turn that only said "received", 33 s before the next task arrived. | An item has a wake flag. A notice that needs no action does not start a turn; it goes with the next line. | A5a |
| 13 | Each gate run started a new reviewer pane. Two idle reviewer panes stayed. They were not members, so no limit counted them and nothing closed them. | A pane that a gate starts belongs to the Mission: it counts, and `mission close` closes it. A workflow role can bind to a seat. | B3a, B4a, C3a, C3d |
| 14 | The lead put the command, the app part, the contract, the tests, and the manual of `create` into one task. It took one hour and a review of 45 files. | The guide for leads gives a size rule: one task is one change that a reviewer can read. The worktree slice becomes A1a, A1b, and A1c. | C4, A1a–A1c |
| 15 | `prowl close` and the new `archive` do not protect a plain command that reports no progress (a build, a test run). | `mission close` uses the close protection, lists the panes that it protects, and needs `--force` to continue. The protection gap is a separate fix. | B3a |
| 16 | After the Mission, the review of this plan started with a dispatch to an agent that had to run Review Loop from its own pane. `prowl workflow run` refused it with `DISPATCH_PENDING`: a pane with a pending dispatch cannot be the source of a workflow. The parent had to abandon its dispatch. | The receipt of a workflow step is a record of its own, and an open task does not block a run. Without this, a member that holds a task cannot enter its gate. | A4a |

The slice names in the table are those of [slices.md](slices.md) after the reviews of this
plan (Review Loop with three rounds, then three independent reviews). Those reviews are not a
part of the spike; their results are in the plan and the slices.

## Not tested

- A Codex member, and a member whose caller identity needs the Mission token.
- A child Mission, the depth limit, and the limit of live members.
- An app restart in the middle of a Mission, and resume.
- A context compaction of a member. No member reached it in this run.
- The folder trust behavior of Claude Code and Codex in a new worktree. The two Claude Code
  members ran in the unrestricted mode and did not ask.
- Two tasks on one member at the same time.

## Refs

- The discussion paper [proposal.html](proposal.html), sections 6, 8, and 18.
- Review Loop runs `27AC4AE3` and `A5B4BCD7` (local run records; history keeps three days).
- The code of slices A1a and A1b is on the local branch `feature/cli-worktree-commands`. It ships in
  its own pull requests.
