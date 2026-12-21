# Sync Settings Between Macs

> Keep your Agent Profiles, Global custom commands, workflow settings, and workflows in
> one folder, `~/.prowl/config/`, and back it up, put it in Git, or sync it. Prowl has no
> sync service: you select the tool.

**Keywords:** sync, prowl sync, backup, dotfiles, git, iCloud Drive, Syncthing, portable config, config folder, second Mac, migrate settings, conflict, global.local.json

**Related:** [settings](settings.md) · [agent-profiles](agent-profiles.md) · [workflows](workflows.md) · [settings-fields](../reference/settings-fields.md#portable-config-folder)

## What is in the folder

| Path in `~/.prowl/config/` | Content |
|---|---|
| `profiles/<uuid>/profile.json` | One Agent Profile. It has the icon and color, and the names of the environment variables, not their values |
| `profiles/<uuid>/AGENTS.md` or `CLAUDE.md`, `profiles/<uuid>/skills/` | Optional instructions and skills for a Dedicated Home |
| `profiles/<uuid>/icon-<uuid>.png` or `.svg` | The image, if the profile has one as its icon |
| `profiles/index.json` | The order of the profiles in the menu |
| `commands.json` | Global custom commands |
| `workflow-preferences.json` | Settings of bundled and personal workflows |
| `workflows/*.pwlworkflow` | Your workflows |

All other files in `~/.prowl/` are for this Mac only. Do not sync them. In particular:

- `~/.prowl/global.local.json` holds the values of the environment variables.
- `~/.prowl/agent-profiles/` holds the Dedicated Homes, with their sign-in data.
- The repository list, the repository settings, and the sidebar layout use paths of this Mac.

## Dedicated Home files

After you connect, open **Settings › Sync › Dedicated Home Files**. Select a profile
to see its instructions and skills. Each row shows the state on this Mac. A link
to the sync folder does not confirm a push or a running session's loaded files.
Choose **Move to Sync Folder…** for a local item or **Create in Sync Folder…** for a
missing one. You can choose either or both.
Check the contents first. Use a trusted private repository because instructions and
skill scripts can change what an agent does.

Prowl moves the item under `config/profiles/<uuid>/`, creates it empty if missing,
and leaves a symbolic link in `agent-profiles/<uuid>/`. The next sync sends the files.
**Show in Finder** opens the portable copy. Edit that copy directly. An editor that
replaces a link on save can leave a separate local file.

- Codex uses `AGENTS.md`. Claude Code uses `CLAUDE.md`. Both use `skills/`.
  Keep the generated `skills/.gitignore` so Git can store an empty folder and skip
  the Codex system skills. Resolve links, embedded repositories and ignored user
  files before moving a skills folder. For a skill link from `prowl skills install`,
  run `prowl skills uninstall --profile <id>` (the profile UUID), move the folder, then install again:
  in a synced folder the link stays on this Mac through `.git/info/exclude`.
- Switching between Codex and Claude Code keeps the same profile ID, home and
  skills. Prowl does not copy instructions between formats. A synced instruction
  file for the other runtime stays under **Other Runtime**. Its existing link
  stays on this Mac. New Macs link only the current runtime's files. After you
  switch back, pull to restore a missing link.
- Setup, **Sync Now**, automatic sync and `prowl sync pull` apply links on each Mac.
  A local file, custom link or folder with user skills stays in place. If you see
  `PROFILE_FILE_CONFLICT`, compare both copies, keep the desired content in the
  sync folder, move the local item aside and pull again. Prowl can set aside an
  empty or system-only folder as `skills.local-<uuid>` in the home.
- Resolve Git conflicts before starting the agent. Linked files show the working
  copy, including any conflict markers. **Stop Syncing** keeps the files and links.
  Removing a profile leaves the portable files in the repository. Trashing its
  home only trashes the local folder and its links.

## Before you share the folder

Prowl keeps environment variable values and repository paths out of the folder. It does
not change the text that you typed:

- the command of a Global custom command;
- the Extra Arguments of an Agent Profile;
- the files of your workflows.

Look for tokens and for paths of your Mac in that text. Put a secret in an environment
variable row of the profile, not in a command. `prowl sync` scans the changes before each
commit and push, and stops at a value that looks like a token or a private key; see
[cli](cli.md#prowl-sync).

## Sync with `prowl sync`

`prowl sync` puts the folder in a Git repository and keeps it in step with a private
remote. It works with Prowl open or closed, and it never waits for input.

**The first Mac.**

```bash
prowl sync setup git --create prowl-config     # a private GitHub repository, through gh
# or: prowl sync setup git <your private repository URL>
prowl sync                                     # the first push
```

**A second Mac.** Run the same setup. When the second Mac has its own settings, setup
asks for a choice:

```bash
prowl sync setup git <URL> --dry-run           # see what setup would do
prowl sync setup git <URL> --merge             # keep both; the first `prowl sync` merges them
prowl sync setup git <URL> --replace-local     # use the remote; this Mac's config/ goes to the Trash
prowl sync
```

**Every day.** `prowl sync` commits the changes of this Mac, pulls, and pushes.
`prowl sync pull` and `prowl sync push` do one direction. `prowl sync status` shows the
state. Each command that changes data takes `--dry-run`.

**A conflict.** The first merge of two Macs usually conflicts in `profiles/index.json`.
`prowl sync` does not resolve conflicts: it stops, lists the files, and prints a prompt
that you can give to a coding agent. Resolve the files, stage them with
`git -C ~/.prowl/config add <file>`, then run the continue command that the output gives
(`prowl sync`, or `prowl sync pull` after a pull). `prowl sync abort` undoes the pull.

See [cli](cli.md#prowl-sync) for every option.

**In Settings.** Settings › **Sync** does the same without the command line: **Connect**,
**Sync Now** (with **Only Bring In Changes** and **Only Send Changes**), **Stop Syncing…**,
and for a conflict **Copy Prompt for an Agent**, **Undo the Pull** and **Finish Pull** /
**Finish Sync**. It uses the same operations and lock as `prowl sync`, so a sync from the CLI
and one from Settings never run at the same time.

**Automatic sync.** While Prowl is open, it can sync by itself: once after it opens, about 20
seconds after you change a setting (at most 2 minutes into a series of changes), and when you come
back to Prowl after 5 minutes or more. A connection made in Settings has it on; a connection made
with `prowl sync setup` has it off. Turn it on or off with **Sync automatically while Prowl is
open** on the Sync page. The CLI has no option for it: `prowl sync` runs only when you run it.

- An automatic sync never sends a value that looks like a secret, never finishes a merge, and does
  nothing while a Git operation is in progress in the folder. When the repository address of the
  folder changes, it pauses; **Resume Automatic Sync** accepts the new address.
- When it cannot reach the repository, it tries again after 1, 5, 15 and then every 60 minutes,
  without a message. After 24 hours without a success, it pauses.
- Any other problem (a conflict, a value that looks like a secret, a Git name that is not set)
  pauses it. Prowl sends one notification for the problem, and the **Sync** row in the Settings
  sidebar shows a yellow mark until it is fixed. A conflict shows the mark too, whatever started
  the sync.
- **Undo the Pull** pauses it, so that it does not make the same conflict again.
- **Only Bring In Changes** and `prowl sync pull` stay one-way: a change sends only an edit that is
  not committed yet. Commits that a pull leaves to send go at the next launch or return to Prowl.
- A successful **Sync Now**, **Finish Sync** or `prowl sync` ends the pause, and so does
  **Resume Automatic Sync**.
- When a sync changes a setting while you edit it, Prowl does not save your edit over the new
  value: make the edit again.

## Put the folder in Git by hand

```bash
cd ~/.prowl/config
git init -b main
git add .
git commit -m "Prowl settings"
git remote add origin <your private repository>
git push -u origin main
```

Use a private repository.

**A second Mac that did not run Prowl yet.** Clone the repository to the same path before
the first launch:

```bash
mkdir -p ~/.prowl
git clone <your private repository> ~/.prowl/config
```

**A second Mac that ran an earlier Prowl, but not this version yet.** That Mac has no
`~/.prowl/config` yet. If you clone the repository there before the first launch, the
first launch keeps the cloned files and does not merge the settings of this Mac into
them. A file that the clone does not have gets the value of this Mac. The settings of
this Mac stay in `~/.prowl/global.user.json` and its workflows in `~/.prowl/workflows`,
so nothing is lost, but Prowl does not show them. To keep them, launch this version
once first, then follow the next case.

**A second Mac that has `~/.prowl/config` already.** Commit its settings first, then
merge. Without that commit, Git refuses the merge because it would replace files that
it does not track.

```bash
cd ~/.prowl/config
git init -b main
git add .
git commit -m "Prowl settings of this Mac"
git remote add origin <your private repository>
git fetch origin
git merge --allow-unrelated-histories origin/main
```

The two Macs have different `profiles/index.json` files, so this merge stops with a
conflict in that file. Keep one side (or put the IDs of both in `order`), then:

```bash
git add profiles/index.json
git commit
git push -u origin main
```

You can also make `~/.prowl/config` a link into a dotfiles repository, or point a sync
tool (iCloud Drive, Syncthing) at the folder.

**If `workflows` is a link.** When `~/.prowl/workflows` was a link before the update
(for example, into a dotfiles repository), `~/.prowl/config/workflows` is a link to the
same place. Git stores the link, not the workflows: sync that other folder by itself, or
replace the link with a real folder before you commit.

## What to do on each Mac

- **Enter the environment variable values.** A profile from another Mac has the variable
  names only. The row shows a warning and is not applied at launch until you enter a
  value on this Mac.
- **Sign in to each Dedicated Home.** A profile with **Use Dedicated Home** gets a new,
  empty home on each Mac. The first launch of that profile is the sign-in.
- **Update Prowl.** A version without profile colors and icon images shows no icon for an
  image, and removes the color when you edit that profile there.
- **Install the agent CLIs.** A profile for a CLI that is not installed is shown as not
  available.

## When the folder changes

Prowl follows the folder while it runs. After a pull or a sync, the Settings pages and
the Agents menu show the new data in about a second. A restart is not necessary.

Prowl writes only the files that an edit changes: an edit to one profile does not put
back the old content of a different file. An edit that you make in Prowl at the moment
of a pull is dropped, and the page shows the pulled data. Do not edit settings in Prowl
while a pull or a sync runs: in a very short time after it, an edit can still undo a
part of the pull. Commit the folder before a pull, so that Git can restore a file.

## Conflicts

Each profile is one file, so two Macs that edit different profiles do not conflict. The
file that conflicts most often is `profiles/index.json` (the order).

A file with conflict markers cannot be read. Prowl then:

- does not change or remove that file;
- does not save the changes that belong to it, and shows **Some changes are not saved**
  with the path at the top of the Settings page;
- continues to use all other files. With a conflict in `index.json` you can still add,
  edit, and remove profiles; only a new order is not saved.

Resolve the conflict in the file. Prowl reads it again at once.

## The first launch after an update

Earlier versions kept this data in `~/.prowl/global.user.json` and `~/.prowl/workflows/`.
The first launch of a version with the config folder:

- makes `~/.prowl/config/` and `~/.prowl/global.local.json` from `global.user.json`.
  That old file stays as it is, and Prowl does not use it again;
- moves `~/.prowl/workflows/` to `~/.prowl/config/workflows/` and leaves a link at the
  old path, so old paths continue to work.

## Gotchas for agents

- Do not edit `~/.prowl/global.user.json`: it is the snapshot from before the config
  folder. Edit the files in `~/.prowl/config/`, or use `prowl profiles`.
- A removed profile on another Mac leaves its Dedicated Home on this Mac, in
  `~/.prowl/agent-profiles/<uuid>/`. Remove that folder by hand if it is not necessary.
- If `~/.prowl/global.local.json` is deleted while `global.user.json` exists, Prowl reads
  the old file one more time, but only to make files that are missing.
