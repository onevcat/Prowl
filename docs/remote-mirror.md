# Remote Mirror (alpha)

Two Prowl apps can view and control the same Host terminal. The Host keyboard stays
available. Each pane has one remote owner. Explicit **Take Over** replaces that
owner; **Retry** and foreground recovery only reconnect when the pane is free.
Ordinary **Mirror** on a pane listed as free does not take over a client that acquired
it after the list was read; use the explicit **Take Over** action.

## Enable and pair

Open **Settings → Remote Mirror** and turn on **Enable Remote Mirror**. The switch is off
by default. While it is off, the Remote Mirror button and the sidebar section are hidden
and the Host cannot start a listener; turning it off stops the Host and closes all mirrors
opened from this Mac.

Below the switch, whether it is on or off, **Prowl Mirror for iPhone and iPad → Get the App…**
shows a QR code to scan with the iPhone or iPad camera. It opens Prowl Mirror on the App Store
(`https://apps.apple.com/app/id6831901271`); the popover also has the link for a browser.

With the switch on, the Settings section has two groups, named by direction:

- **Connect to This Mac**: this Mac is the Host. A paired iPhone or another Mac sees and
  controls its Prowl terminals. The group holds the listener status, **Start Listening**
  and **Stop Listening**, **Start listening when Prowl opens** (off by default),
  **Listen on**, and **Port**. **Paired Devices** below it lists every paired device.
- **Connect to Another Mac**: this Mac is the client. It lists the saved Macs and
  **Connect to a Mac…**. After a pane is selected, the main window comes forward (it
  reopens if it was closed) and shows the mirror.

**Listen on** offers all interfaces (`0.0.0.0`), each of this Mac's IPv4 interfaces by
name, and this Mac only (`127.0.0.1`); a value saved from an earlier version appears as
**Custom**. The address and the port can change only while the listener is stopped. A
valid edit is saved at once, so a start at launch uses the address and port that Settings
shows.

The **Remote Mirror** network button in the toolbar opens a small panel for the frequent
actions: hover to preview, or click to keep it open. It shows the listener status,
**Start Listening** or **Stop Listening**, **Add a Device…**, the devices that are
connected now with their mirrored panes, and **Remote Mirror Settings…**. The icon is gray
when stopped, muted blue when listening, and muted green when at least one pane is mirrored.
A listener is reachable from the local network or a VPN; the internet cannot reach
it unless a router forwards the port. Without a paired device key or a live pairing
code, a connection fails during the TLS handshake.

**Add a Device** opens a modal pairing sheet with a 60-second code and a reachable
Wi-Fi or VPN address and port. A control at the top selects the device to pair: the
**iPhone** page shows a QR code to scan in Prowl Mirror, and a link that shows the App Store
QR code for an iPhone that does not have the app yet; the **Mac** page shows
**Copy Connection Details** (⌘C), which copies the address, port, code, and expiry
together. When multiple addresses are
available, choose **Connection address** first. If the listener is restarting, the sheet waits before generating
its first code; if the listener is off, the sheet offers **Start Listening**. **Refresh Code**
replaces the code; **Cancel** invalidates an unused code without stopping Host or
revoking a device that already paired. When a device completes pairing, the sheet
shows **Paired with** its name and closes by itself. On the other Mac, open
**Settings → Remote Mirror → Connect to Another Mac → Connect to a Mac…** and enter the address (an IP or a
host name such as `mini.local`), port, and code. On iOS, **Pair with a Mac** on the
first launch, or **Add Host…** in the Settings menu (the gear at the top left), takes the same address, port and code, or
scans the QR code. Before any Mac is paired, the same screen offers a **Try the Demo** link: it
opens the app on a sample Mac with agents in every state, so the app can be explored without
a Mac. The demo keeps nothing; **Exit Demo** or **Pair with a Mac** in the Settings menu ends it.
A link to `https://prowl.cat/` on that screen is for people who do not use Prowl yet.
Successful enrollment consumes the code. The client saves its device credential in
Keychain, then opens a new authenticated connection. A pairing-only connection
cannot list or operate panes. No extra long-lived code is required. A saved
enrollment remains available for Retry if the first runtime connection fails.

On Mac, paired Hosts are listed under **Connect to Another Mac** with their name and last
connection time. This list holds addresses only, stored outside Keychain. Records written
by an earlier version are imported from Keychain once, when the Remote Mirror section of
Settings first shows with the switch on; if that import fails, a hint keeps
**Connect to a Mac…** available and **Try Again** repeats it. Click **Connect** beside a Host to
authenticate and open the pane picker without entering the address or code again.
The **…** menu offers **Rename…**, a name shown on this Mac only, and **Forget**,
which removes the saved access. Saved entries do not imply that the Host is
online; connection failures appear in the connection sheet. In the connection
form the code field appears only when this Mac has no saved access for the
address. If the Host no longer recognizes this Mac, for example after **Revoke**,
the attempt fails at once with an explanation and the code field appears. A
refused port, an unreachable address, or an unresolved name also fails at once;
an unanswered connection gives up after ten seconds. Saved credentials survive
Host stop/start and App restart. They do not discover a changed IP address. On iOS,
a paired Host stays in the Hosts list with its credential and reconnects without a
code; **Rename** changes the name shown on the phone, **Forget** removes the entry and
its credential, and a Host that no longer recognizes the device needs a new pairing
through **Add Host**. The Agents screen then says so at once and stops trying by itself,
because the Host stops answering an address after 12 rejected attempts in a minute; pairing
again from **Add Host** connects without a restart of the app. A wrong pairing code and an
address where nothing listens fail at once too, with the reason. A new Host or revoked
device requires a fresh pairing window. Old experiment keys are not migrated. When the app
goes to the background, an open pane closes its mirror so the Host frees the pane; when the
app comes back, the pane connects again by itself and a message still in flight is checked
with its receipt.

If the saved devices cannot be read (for example, the keychain is locked), **Paired
Devices** shows the failure and **Try Again** in place of an empty list.
**Paired Devices** in Settings lists paired devices, also before the listener starts, with **Connected** and the active mirror
count, **Last seen** for a device that is offline, or **Paired · never connected**,
plus mirrored pane names and **Revoke**, which asks for confirmation. Each active
mirror has a green dot and a red disconnect button; the toolbar panel shows the same rows
for the connected devices, without **Revoke**. **Disconnect** asks for
confirmation, then disconnects only that mirror. The terminal keeps running,
other mirrors remain connected, and the device stays paired and can reconnect.
If that connection has already ended or been replaced, confirmation does nothing. A device
browsing panes can be connected with zero mirrors.
Each device shows an iPhone, iPad or Mac icon from the platform that it reported at pairing;
a device paired by an earlier version shows a generic icon until it pairs again.
Device labels use the Mac local host name or the iOS system device name; pairing
does not resolve a DNS name to obtain this label.

Revocation removes the persisted secret and disconnects all connections for that device;
other devices remain connected. **Revoke All Devices…** asks for confirmation, then
removes every device's saved authorization, including offline devices, disconnects
all clients, and invalidates the current pairing code. **Revoke** and **Revoke All Devices…**
do not start a stopped listener. A running Host keeps listening and
local terminals keep running. Saved client connections cannot reconnect until each
device pairs again with a fresh code. In the Mac connection form, **Pair Again…**
shows the code field and bypasses saved access even if the connection error was
reported as a network failure. Device records are limited to 64. If enrollment
succeeds on Host but its response or the client's save is lost, open a new window
and remove the unused device record. Unreadable saved entries are omitted from the Host list without deleting them.
Errors that prevent pairing or connection remain visible in plain language, naming
the address and the reason; a port already in use or an address this Mac does not
have stops Host with the same kind of message. Keychain
status codes are logged for diagnosis. Credentials are never stored as plaintext.

The pairing window changes the listener's TLS keys. Prowl waits for the old
listener's cancellation before rebinding its port; established connections survive.
Pairing success is sent only after the replacement listener can accept the new device credential.
Stopping Host closes remote connections but leaves Host programs running. Closing a
mirror only unsubscribes. Quitting Prowl does not promise that its programs survive.

## Panes, display and history

The Client sidebar lets you select a mirror by clicking anywhere in its row.
The native window toolbar places the pane title and subtitle after the Remote
Mirror button. The center shows connection status and the Host address; hover for
the full pane name, directory, and Host endpoint. On the right, the display-size
toggle switches between **Fit to Window** and **Original Size** with one click;
its icon shows the current mode. **History** opens retained text, and the red
disconnect icon closes that mirror without stopping the Host program.
**Retry** or **Take Over** stays visible when needed, and **Live Terminal** returns
from history to the live view.

Choose an existing pane or use **New Pane…** on Mac. Existing panes use their
terminal and worktree names without generated Tab N labels. The whole pane row
is clickable; **Refresh Panes** and **Cancel** share the bottom action row.
A project that has never opened a terminal is not yet a pane, but its worktree is
available in **New Pane…** on a current Host. The Host terminal owns the
grid. On connection and after a Host resize, the Mac client waits for the local
grid to match before it displays the frame. This keeps the first rows in view.
Mac clients default to **Fit to Window**, shrinking the complete terminal to
fit without changing the Host PTY. **Original Size** restores readable native-size
glyphs with local panning. It starts at the top; subsequent window resizes preserve
the manual scroll position within the available bounds. Large Host grids can make
Fit to Window text small. iOS
renders replacement text with local reflow. Cleared output is not an archive.

On iOS, the first launch asks you to pair with a Mac. After that the app opens on the
agents of the last Mac you chose, titled with the Mac's name; the Settings menu (the gear at the top left)
switches the Host, adds one, or opens **Settings…**. The menu lists up to five Hosts; with more,
**All Hosts…** opens Settings. The gear shows a red mark when the Mac cannot be reached.
**Settings** holds **Hosts** (tap one to show it, swipe to rename or forget, **Add Host…**),
**Notifications**, and **About** (version, website, privacy policy, terms of use). In the demo,
Settings shows About only. Three counts on
top show how many agents are **Blocked**, **Working** and **Done** (finished and not looked
at yet); tap one to show only those agents, tap it again to show all. The panes follow the
Mac sidebar: projects in sidebar order with their repository color and group, agents
sorted blocked, working, done, idle, each with its agent mark, tab title, worktree and how
long ago its state changed. Working shows the Bagua spinner, as on the Mac. Terminals
without an agent fold into one row per project. A pane opens in **Chat** when the
conversation is available and in **Terminal** otherwise. Its title shows the pane's name
and, under it, its state and project / worktree. The toolbar button next to **…** switches
Chat and Terminal on the same connection, and a Terminal pane whose agent starts moves to
Chat by itself unless you chose Terminal. A lost connection shows its reason with
**Reconnect** (or **Take Over** when another device mirrors the pane), and a blocked agent
shows what it waits for above the composer. The **…** menu holds **History** and **Live
Output** for the terminal, **Reconnect** or **Take Over**, and **Disconnect**. The list keeps refreshing behind the pane, so a new agent or a closed pane
is noticed within a few seconds.

On a Host advertising remote scrolling, **Scroll Up** and **Scroll Down** (round buttons that
float at the bottom right of Terminal, above **Latest**) move the live Host terminal by its current pane height minus three rows (at least one
row). Native scrollback moves by that exact number of rows. Application-owned
scrolling receives the equivalent precision wheel distance. Internal Agent defaults account for known application
wheel steps: Codex uses three rows per event and reserves eight pane rows for its
composer/status area, in addition to the three-row overlap. Unlisted Agents use
one row per event with no extra reservation. These are compiled constants, not
user settings, and never affect native Ghostty scrollback. Host precision-scroll
settings and application behavior can still affect TUI distance. These buttons sit above the live
view on all clients. Wheel and touch gestures only move the local readable view;
they never request remote scrolling. Each completed remote scroll resets the local
reader to the top in both directions, including Mac Original Size mode. On iOS the
two buttons are a small capsule at the top right of the reader, with **Scrolling…** or
an error to its left. The reader follows the newest output while its end is in view;
after you scroll away, an arrow button returns to it and following starts again.

A current Host sends frame-matched boundary state. **Scroll Up** is disabled at
a known top and **Scroll Down** at a known bottom. Native terminal scrollback can
provide these boundaries. Application-owned TUI history, or a screen whose range
cannot be established, leaves them unknown and the buttons available. An unchanged
frame does not prove a boundary. Older Hosts without boundary metadata keep both
directions available when remote scrolling is supported.

**Scrolling…** remains visible until a fresh Host frame confirms the request,
or a five-second timeout ends the wait. A boundary that does not change the frame
still completes. Requests are never automatically replayed after uncertainty.
The Host handles scrolling using its terminal's negotiated mouse/alternate-scroll
mode, aimed at the center of its grid. Application-specific scroll regions or
bindings can change the distance or response; this is not an exact line-number
navigation contract. Both devices share the Host view, so scrolling can move the
Host user's view too. An older Host leaves remote scrolling unavailable, and the buttons do
not show.

The Mac client keeps the original styled terminal while an application redraws
its own screen. Native terminal scrollback also keeps its styles when both Macs
support styled scrollback and the viewport can be reconstructed safely (see
**Native history appearance on Mac** below). Otherwise it displays
**Host scrollback · Plain text** using that viewport's physical rows. Returning
to the active viewport restores the styled terminal. This is selected from
terminal state, independent of the Agent being run; mobile remains text throughout.

History remains a separate, read-only view. Its scrolling and page loading do not
send remote scroll input or change the frozen snapshot. No output archive or
cross-frame text merging is added.

Host samples subscribed panes every 200 ms and allows only one unacknowledged frame
per subscription. Unchanged frames are omitted; text geometry and truncation are
also part of the change check. No subscriptions means no terminal sampling.

**History** pages one frozen retained-text snapshot, 200 lines at a time, with a
2 MiB UTF-8 budget. Refresh starts a new snapshot. Graphics, link targets and cursor
shape are not guaranteed by the formatter. Disconnected output remains visible,
with input disabled and a reason/retry action.

## Create from Mac

After connecting, **New Pane…** lists Host worktrees, including worktrees with no
open terminal. Choose **Shell** or **Agent Profile**; a Profile may include an
optional initial prompt. **Create and Mirror** creates one background tab through
the public CLI router and opens its mirror. The Host selection and focus stay put.
The display uses Host Profile availability; unavailable Profiles cannot launch.
An older Host that only advertises Profile creation does not offer Shell.

**Back** returns to existing panes. If creation cannot be confirmed, the form keeps
its values and blocks another creation; inspect the pane list before starting a
new connection to try again. No creation is replayed automatically after a timeout,
cancellation, or disconnect. Closing a mirror still leaves the Host program running.

## Create and send from iOS

**New Session** (the **+** on the Agents screen, or a project's **…** menu) is shaped like
the composer: the optional first message on top, and under it two menus. The project menu
lists the Host's repositories, with worktrees as a submenu, and starts on the project you
came from. The Profile menu shows each Agent Profile's agent, model and effort, and greys
out unavailable ones with the reason. The last Profile you started is chosen again. The
arrow starts the session and opens it. Host creates a normal background tab through its
public CLI router. There is no special AI Control Console, bundled private control
skill, or separate agent-launch implementation. Profile settings determine model
and permissions. The first message goes in as typed: unlike `prowl create --prompt`, a
session started from the phone has no dispatch receipt and no completion instruction, because
you read the reply yourself.

When the Host offers it (`profile-edit-v1`; update Prowl on the Mac when it does not), the
Profile menu ends with **Add Profile…** and **Edit “<name>”…**. Each opens a sheet over New
Session:

- **Add Profile** first asks what the Profile starts from: an agent of the Mac (installed
  agents first), or a Profile to copy. The form follows, with the name and what the agent
  supports of model, reasoning effort and mode. The name follows the agent and the model
  until you type one. The Mac suggests models and efforts; you can type another value, and
  an empty field means the default of the agent. The Mac stores nothing before **Save**:
  **Cancel** leaves it as it was.
- **Edit** changes the name, model, reasoning effort and mode of a Profile. The agent of a
  Profile does not change; make a new Profile for another agent. A Profile that has more
  settings on the Mac (Extra Arguments, environment variables, Dedicated Home) says so; the
  phone does not show or change them.
- **Save** stores the Profile on the Mac and closes the sheet. The Profile is selected in
  New Session and the message you typed is still there. An edit applies to sessions that
  start later.
- A Profile that would run unrestricted asks first: **Save as Unrestricted**. A copy can run
  unrestricted through settings that it keeps on the Mac, also when its mode says Standard.
- When the Profile changed on the Mac while the sheet was open, nothing is saved: the sheet
  keeps what you edited, shows the Mac's new values for the rest, and you save again.
- When the Mac does not confirm a save (the connection dropped or timed out), the app
  repeats the request only when it can prove that the same run of Prowl receives it;
  otherwise it reads the Profiles and reports the save as done only when they show it. In
  every other case the sheet stays open with your values and says that the save is not
  confirmed.

When the Host offers it (`project-add-v1`; update Prowl on the Mac when it does not), the
project menu ends with **Add Project…**, and a Mac without a project offers it in place of
the hint. It opens a sheet over New Session:

- **Suggested** is the first screen: the Git repositories in the folders that hold the
  projects of the Mac, newest first. Tap one to confirm it.
- **Browse Folders on the Mac** starts at the home folder, with links to the folders of your
  projects, and shows one folder level on each screen. A repository opens the confirmation;
  **Use Folder** takes the folder on screen. A folder that macOS protects (Desktop, Documents,
  Downloads, Library, a volume) is tried when you tap it: most Macs have allowed Prowl these
  folders, and then it opens as any folder. When macOS denies Prowl the folder, or the Mac
  does not answer within 10 seconds because macOS asks there whether Prowl may read it, the
  folder does not open and an alert says which of the two happened and what to do on the
  Mac. A field takes a pasted path (`~/` is the home folder of the Mac).
- **Confirm Project** shows what the Mac would add: the name, the kind (Git repository or
  Folder) and the full path. A folder inside a repository adds the whole repository. When New
  Session already lists a project with the same name, the screen also shows the folder that
  holds this one. **Add** stores the project on the Mac (**Select** when the Mac has it
  already); the sheet closes, the project is selected in New Session, and the message you
  typed is still there.
- When the folder makes another project on the Mac by the time you add it, nothing is added:
  the screen shows the new project and you add again.
- When the Mac stored the project and could not open it, the add is done: the sheet closes
  and New Session says why.
- When the Mac does not confirm the add, the app follows the same rules as for a Profile: it
  repeats the request only for the same run of Prowl, otherwise it asks the Mac whether it
  has the project, and reports the add as done only when it does.

The same sheets are in **Settings → Agent Profiles**, one row for each Host entry: the
Profiles of that Mac, and **Add Profile…**. An entry that is not connected, or whose Mac is
too old, says so. Delete, reorder and the other settings stay in Prowl on the Mac.

**Settings → Projects** has the same rows. A Mac shows its projects (the name, the folder,
and the number of worktrees when there are more than one) and **Add Project…**, which opens
the sheet of New Session. For a project that the Mac already has, the sheet says so and
offers **Done**. Removing a project and its worktrees stay in Prowl on the Mac.

After pairing, the empty Agents screen shows what the Mac lacks for a first session: a Mac
without a project shows **Add Project…**, and a Mac without an Agent Profile that can start
a session shows the same **Add Profile…** button. The first session needs no visit to the
Mac.

New Session also separates three states: loading, a failed load with **Try Again**, and a
Mac that has no project or no Profile. When the Mac has Profiles and none can start, the
screen says why.

The app sends the commands of this connection one at a time: a Host accepts one command in
progress for each connection. After a command timed out, the app opens the connection again
before it sends the next one.

A Claude Code, Codex, or Oh My Pi session with a first message opens in **Chat** at once: your
message shows as the first bubble, with a playful line under it while the agent starts. The
real conversation replaces it when the Host finds the agent's transcript, usually within a
few seconds. If that takes more than 10 seconds, the pane shows the terminal instead (for
example when the agent waits on a startup dialog). **Terminal** in the toolbar leaves the
wait at any time. A session with any of these agents but no first message also opens
in **Chat**: when the Host detects the agent, usually within a few seconds, Chat asks for the
first message. A startup dialog of the agent (for example, trust for the folder) shows its
choices above the composer. The agent writes its transcript after the first message, and the
conversation shows it. For Oh My Pi startup dialogs, switch to **Terminal**. Other agents,
including Pi, open on the terminal.

Every Send first reads public `list`. A detected Agent uses structured `agentsInput`
(`agents.input`), advertised by the `agent-input` capability. Update Host if this
capability is missing; mobile clients never fall back to task dispatch.
Interactive input delivers the message as written, without a `[Prowl]` prefix or a
completion instruction. It creates no dispatch record and does not require
`dispatch-complete`. An existing pending automation receipt is neither completed nor
abandoned and does not block this human input, just as local typing does not settle
an automation task. Like typing at the Mac, a message also goes in while the agent works:
the agent queues it or steers its current turn by its own rules (Claude Code queues it,
Codex adds it to the running turn). Only a blocked agent, one that waits for an answer to a
question or permission, refuses the message. The local input protections still apply.
Host rechecks the exact subscribed pane and lease, plus input protection, before delivery.
In a shell pane, the composer runs a command. The Host takes it only while the shell waits
for a new command at its primary prompt, which it learns from Ghostty's shell integration
(zsh, bash 4 and later, fish; not the macOS `/bin/bash` 3.2). It refuses when a program
such as `vim`, `less`, `ssh` or a script runs in front of the shell (and names it), at a
continuation prompt of an unfinished command, while a command such as a `read` waits for
input, and while someone types on the Mac. It clears the prompt line first (⌃E, ⌃U), so an
old draft on the Mac cannot join the command; ⌃Y on the Mac brings the draft back. A
one-line command is typed. A command with several lines or a tab is pasted, and only to a
shell that takes bracketed paste. Local CLI `send` and Mac mirror keyboard input keep their
direct-input behavior.

Shared Agent input delivery rejects IME composition and recent Host editing. Claude must
have a recognized empty composer; a dim hint in it counts as empty whatever its words: the
`Try "…"` hint of a fresh session, the prompt suggestion Claude Code shows after a turn, and the
queued messages hint of a running turn. It inserts text, waits up to two seconds for the paste echo, and only then sends
Enter, provided the surface/Agent/edit revision is unchanged. The echo may wrap anywhere,
also between two CJK characters; only spaces inside a row must match. Codex has an explicit
idle-composer rule. For both, the delivery boundary reads the formatter's dim styling, not the
hint's wording, so a rotating placeholder stays a hint and an identically worded draft stays a
draft; an image or paste marker is a draft whatever its styling. When an earlier delivery left
its text in the composer without Enter, the same request gets Enter alone instead of a second
copy, but only for exactly that text and only while nobody has edited the composer since. A draft
that merely looks the same on screen (a collapsed paste marker, whitespace) is not trusted. Unknown layouts, other drafts and attachments refuse delivery,
and the refusal quotes the start of the draft.

A draft someone left in the Agent's input box refuses the message, and the refusal carries
the draft's text and whether the Host could replace it (`on_draft`, docs-ai 090). On request,
the Host clears a replaceable draft the Agent's own way before the paste: Claude Code stashes
it with ⌃S and puts it back in the box by itself after the message is sent (⌃S toggles it);
Codex kills its lines with ⌃U. `on_draft: discard` removes the draft so that it does not come
back: Claude Code gets ⌃E then ⌃U (⌃U alone removes only the text before the cursor), which
is verified for a draft of one row; Codex's ⌃U already removes it for good.
Every key goes under the same guard as the mirror's other keys, the box is re-read as empty
before the text goes in, and the receipt names the replaced draft. Devin drafts and a box that
does not read empty after clearing keep refusing.

A successful input receipt confirms delivery, not Agent completion. Replies are
correlated by UUID. Unknown delivery preserves the draft and is not automatically
replayed; reconnection queries the original request receipt on the same Host run.
If delivery stops after paste but before Enter, text may remain in the Host composer;
check it before retrying.

Host retains up to 1024 mutation receipts per App lifetime, and rejects further mutations
when full. Catalog reads do not consume this budget. A retained mutation ID reused with
different parameters, or sent by another paired device, is rejected. Takeover/disconnect cancels input still waiting for readiness. Explicit device revocation or Host stop
also cancels pending Profile preparation, including requests whose connection was
already lost. A plain disconnect alone does not cancel accepted Profile creation;
check Host before retrying an uncertain result. Existing terminal programs continue.

## Set up Agent Profiles from a paired device

A Host that advertises `profile-edit-v1` lets a paired device create an Agent Profile and
change its basic fields, so a person who is away from the Mac can make the Profile that is
missing. The Host runs the public `prowl profiles runtimes`, `prowl profiles add` and
`prowl profiles update` commands (see `docs/components/cli.md`); there is no private setup
command.

- **What a device can set.** Name, agent (only at creation), model, reasoning effort and
  execution mode. A device can also duplicate a Profile: the copy keeps the Extra Arguments,
  environment variables, icon and placement of its source on the Mac, and drops the
  Dedicated Home. Delete, reorder, enable and disable stay on the Mac.
- **What stays on the Mac.** No command returns an environment value or the Extra Arguments,
  and a request that tries to set one of them is an invalid message. A Profile that has such
  settings is marked `has_advanced`.
- **Unrestricted needs a confirmation.** The Host stores a Profile that runs unrestricted
  only when the request says that the person confirmed it. This applies to the mode that
  takes effect: a duplicate can show Standard and run unrestricted through the Extra
  Arguments that it keeps.
- **Two editors.** A change carries the `revision` of the Profile that the person saw. When
  the Profile changed since, on the Mac or from another device, the Host stores nothing and
  answers `PROFILE_CONFLICT`. Settings on the Mac shows a remote change at once, also in an
  open Profile editor.
- **Visible on the Mac.** Each stored change shows a toast in Prowl on the Mac, for example
  "iPhone added the Agent Profile “Reviewer”", and writes one line to the unified log. The
  toast names the Unrestricted mode. There is no stored history.
- **Repeats.** A device that lost a response repeats the request with the same request ID
  and gets the first result; `profiles add` is also safe to repeat by its Profile UUID.

The setup commands change nothing on screen: no selection, focus or window change.

## Add projects from a paired device

A Host that advertises `project-add-v1` lets a paired device add a folder on the Mac as a
project, so a person who is away from the Mac can start a session in a repository that Prowl
does not have yet. The Host runs the public `prowl projects suggest`, `prowl folders list`,
`prowl projects resolve` and `prowl projects add` commands (see `docs/components/cli.md`).

- **What a device can do.** See the Git repositories next to the projects the Mac has, browse
  the folders of the Mac one level at a time, see the project that a folder makes (a folder
  inside a repository makes the repository root), and add it. Remove, clone and new folders
  stay on the Mac.
- **Protected folders.** macOS asks before an app reads Desktop, Documents, Downloads,
  Library (with iCloud Drive) or a volume, and nobody may be at the Mac to answer. Most
  people have allowed Prowl these folders, so the Mac tries one, but only the folder that
  the device named: a listing shows a protected subfolder by its name only and does not
  open it, so a look at the home folder asks for nothing. A try ends in one of three ways:
  the folder is read; macOS denies it; or the read does not return within 10 seconds,
  because macOS asks on the Mac. The last two answer `FOLDER_NEEDS_MAC` with the reason
  (`denied`, `no_answer`). A try can so leave a macOS prompt on the Mac for the person to
  answer there; while it is open, later requests for that folder and for the other
  protected folders answer `no_answer` at once and start no other read.
- **Confirmed target.** An add carries the root that the person saw. When the folder makes
  another project now, the Host adds nothing and answers `PROJECT_TARGET_CHANGED`.
- **Visible on the Mac.** Each added project shows a toast in Prowl on the Mac, for example
  "iPhone added the project “FengNiao”", and writes one line to the unified log. A folder that
  the Mac already had shows no toast.
- **Repeats.** A device that lost a response repeats the request with the same request ID and
  gets the first result; an add of a project that the Mac has returns it as already added.

The add changes nothing on screen: no selection, focus or window change.

## Conversation view

A Host advertising `conversation-v1` can serve a pane as the agent's conversation instead
of its screen: the Host reads the agent's own transcript (Claude Code, Codex, or Oh My Pi),
its hooks and its OSC 7501 status, and sends normalized events (turns, messages, tool
cards with bounded output and diffs, prompts, status, session changes). The pane list
marks each pane `available`, `pending` (agent known, transcript not yet resolved) or
`unsupported`; Shell panes and other agents keep the text view. A client can switch a
pane between the conversation and the text view on the same connection, and resumes by
sequence after a reconnect while the Host still retains the feed (ten minutes). Assistant
text arrives when a message completes; `working` comes from the agent's status. Codex
without trusted hooks reports tools only when they finish and no approval content. See
[wire contract](remote-mirror-wire.md#conversation-stream-conversation-v1) and
docs-ai 087.

For Oh My Pi (`omp`), Chat shows messages, tool calls, their results and the pane's
status. If the only clue is a recent session file, Chat waits for a match to the pane.
The Host sends up to 4 KiB of text per result and 8 KiB of the diff that `edit`
reports. These can contain source code. It skips private thinking, image data and file
snapshots. Switch to **Terminal** to answer an Oh My Pi question or approval request.

The iOS client renders the stream as a chat: your messages in bubbles on the right (long
ones fold after twelve lines), the agent's Markdown as text (headings, lists, quotes, code
blocks and tables), and each run of tool calls between two messages as one quiet row
("6 tool calls", with failures counted in red and the running call shown with a turning
hourglass while the agent works). A row opens to one line per call, and a line opens its command, changes and output
in a sheet. Thinking the agent shows as text in its pane (Claude Code's visible thinking,
Codex's reasoning summary) is its own row between the steps, in secondary type. When a
background command, agent or monitor of Claude Code finishes, Claude Code wakes the model with
a task notification; the chat shows its summary as one line (orange when the task failed or was
killed), not as a message. While the agent waits on a choice (a permission, a question, Codex's approval, or the folder
trust question Claude Code and Codex ask before the first turn in a new folder), a panel
above the composer shows the question, what it is about (the command to approve and, when
Claude Code gives one, its note on why the command needs approval; the folder for a trust
question) and the choices; tap one to answer. In a multi-select question, each tap checks or unchecks a box
on the Mac and **Submit** sends the checked ones. A question in several parts ends on Claude's
"Ready to submit your answers?" page, which the panel offers too. The Host checks that the Mac
still shows the same question before it presses any key, so a stale tap is refused with a
reason, and typed answers stay on the Mac. The panel shows the whole text of what the question is about; a long command scrolls inside its box. The panel takes at most half the pane, so the chat or the screen stays readable on a short display such as a phone on its side; answers that do not fit scroll inside the panel. Answered prompts leave one line in the chat. Instructions that Prowl adds to a launch prompt, such
as the dispatch completion protocol, fold under **Prowl instructions** in your message.
The pane title and status share a leading edge. On a narrow screen the project and worktree
names give way to the status indicator.
On a wide screen such as an iPad, the chat and its composer keep a readable column in the
middle. The chat opens at the newest message and stays there as messages arrive. The arrow button shows
only after you scroll away from the end and returns to the newest message. While you type, the
Hide Keyboard button shows too. Both float above the composer in one row, Hide Keyboard at the
left edge and the arrow at the right edge; the chat leaves room under its last message so the
button does not cover it. While the agent works and the
composer is empty, its button becomes **Stop**, which presses Escape on the Mac after you
confirm. In Terminal, agent and shell panes get a key bar ordered by use, with Return first. An agent
pane's bar is Return, ↑, ↓, esc, ⇥, ⇧⇥, ←, →, ⌃C: the arrows and Return work a TUI's menus,
and ⌃C, which can end the agent, is last. A shell pane's bar is Return, ⌃C, ⇥, ↑, ↓, esc, ←, →,
⇧⇥: ⌃C stops a command, Tab completes and the arrows recall history.
When the Mac refuses a key or Stop, for example because someone is typing there, the reason
shows above the composer. The prompt panel shows in Terminal too, above the key bar. While a message is still on its way to the Mac, the key bar and prompt answers wait.
When the agent is blocked and the Host cannot read the question as a menu (a dialog layout it
does not know, or a typed answer), there is no prompt panel. A red **Blocked** strip shows
instead. In Chat it has **Answer in Terminal**, which opens the terminal screen; the dialog
is on that screen and the key bar answers it. The strip says "on the Mac" only when the Host
takes no keys for the pane.
The iOS app logs connections, prompts and Host command results to the unified log under the
subsystem `com.onevcat.prowl.mirror-ios`; collect it with Console.app or `log collect --device`.
The floating composer
under both views sends through `agents.input`; a note appears only when the Host refused
something or a receipt needs a look. While the agent works, Send still delivers: the agent
gets the message as if it was typed on the Mac. When a draft in the agent's input box on the
Mac refuses the message, a card above the composer shows that draft and asks what to do:
**Replace and Send** has the Host clear it first (Claude Code stashes it and puts it back after
the message is sent; Codex's lines are cut) and then sends; **Bring Draft Here** puts the draft's
text in front of the message so both can be merged and sent together, which then removes the
draft on the Mac for good (it is part of the message now, so Claude Code must not bring it
back; a Host from before `discard` stashes it as before); **Cancel** keeps the message on the
phone. A draft the screen cannot carry (an
image, a collapsed paste) can only be replaced or left. After a replacement, the receipt note
says where the draft went. **Replace and Send** always sends unless someone is typing on the
Mac: when the Host's keys do not empty the input box as it reads it (a screen it misreads has
no draft to clear), the message goes in all the same and the note says that the Host could not
confirm the draft was cleared.

## Notifications to paired devices

**Settings → Remote Mirror → Connect to This Mac → Send notifications to paired devices** (off
by default) lets a paired iPhone or iPad get a notification when an agent on this Mac becomes
blocked or finishes (docs-ai 095). The phone turns notifications on in Prowl Mirror and sends
its push token to the Mac; the Mac sends nothing until both sides are on.

- Prowl sends a notification only while you are **away** from this Mac: the screen is locked,
  the display sleeps, or there was no keyboard or mouse input for 2 minutes. While you sit at
  the Mac, its own notifications cover the event.
- A prompt that opened while you were at the Mac, or while the phone was connected, is sent
  once when you leave the Mac or the phone disconnects, if the agent still waits. A finished
  turn is never sent late, and only after the agent worked for at least 10 seconds; an
  interrupted agent is not a finished turn.
- Each paired device in the list shows **Notifications on**, **Notifications off for this
  device**, or **Notifications not turned on in Prowl Mirror**. **Turn Off** stops notifications to that device;
  a new registration from the phone does not turn them on again. **Turn On** allows them again.
  After a push, the row also shows the time of the last one and its result: sent, not delivered
  because the device must renew its registration (it does so when it next connects), or failed
  with the push service's reason (for example `ServiceUnavailable` or `rate-limited`). The
  result is kept until Prowl quits.
- Nothing is sent while Remote Mirror is off, the Host does not listen, the switch is off, or
  no paired device registered.

On the phone, **Hosts → Notifications** turns notifications on for this phone (iOS asks for
permission the first time). Each paired Mac has one row, also when it is paired at several
addresses, with its state (**On**, **Off on the
Mac**, **Update Prowl on the Mac**, **Not connected yet**) and a page that chooses the events:
**An agent needs you** and **An agent finished**. Notifications show only "An agent needs your
attention" or "An agent finished"; the phone decrypts them and keeps the Host's text off the
lock screen. **Show Details** (off by default) shows the tab and worktree name instead, with
what the agent asks (the question and, for a permission, the command) or the start of its last
reply, also on the lock screen. Tapping a notification opens that Host and pane, and connects first if needed;
a pane that has closed since leaves the agents list in view. Turning notifications off, turning off every event of a Host, or forgetting a
Host deletes that Host's push token at the push service, so a Host that is offline at that
moment cannot notify the phone either.

What leaves the Mac: one HTTPS request per notification to the Prowl push service (`prowl-push.onev.dev`), with the
device's push token, a collapse identifier derived from the pane with a key the service does
not have, and the end-to-end encrypted content (the agent's tab and worktree name, the
event, and up to 180 characters of what the agent asks or last replied). The service and Apple cannot read the content. There is no other request: no health
check and no registration of the Mac. For tests with a fake push service only, developers can
point the Mac elsewhere with `defaults write com.onevcat.prowl remoteMirrorPushGatewayURL <URL>`;
a phone's token works only at the service that issued it, so any other service answers `410`
and the Mac drops every registration.

## Protocol and development

See [wire contract](remote-mirror-wire.md). This replaces the earlier experimental
protocol: upgrade both ends together. There is no version negotiation, legacy
64-character key, private `submit/state` protocol, or copied mobile Host fixture.
Mac Host behavior is tested in the real App target; iOS tests its client plus a
native TLS transport and the same fixed wire vectors.

Mac replicas use the separately bundled `prowl-mirror-relay`. Its loopback protocol
is distinct: kind:u8, length:u32 big-endian, payload. A private per-replica token
protects input forwarding. The helper exits on socket/stdin EOF and never launches
a remote program. `make embed-cli-debug` builds/embeds both CLI and helper;
`scripts/test-remote-mirror.sh` runs the App-target mirror tests.

The Ghostty bridge from `onevcat/ghostty` PR #2, with keyboard-mode and styled-blank-cell
export fixes, is pinned at `5afdc9cf7315`.
The default build downloads the matching XCFramework and resources, verified against
`scripts/ghosttykit-checksums.txt`. No sibling Ghostty checkout is required.
Real Agent and cross-device acceptance remain separate from component/socket test evidence.

## Mobile client projects

The iOS client is on the App Store as [Prowl Mirror](https://apps.apple.com/app/id6831901271).
Native clients live in [Mirror/iOS](../Mirror/iOS/) (iPhone and iPad)
and [Mirror/Android](../Mirror/Android/) (phones and tablets; source only, with no
store listing and no prebuilt APK). Each
project retains its own build and test entry points; neither is built by the Mac
App target or release pipeline. See [client setup](../Mirror/README.md).

### Copy connection details to Mac

On Host, open **Add a Device**, choose the Wi-Fi or VPN address reachable from
Mirror, and click **Copy Connection Details**. This single copy includes the
address, port, pairing code and expiry. In Mac Mirror's connection form, paste
into the address, port or pairing-code field; all three fields fill together,
even when pasting into an existing value. Click **Connect** to pair. Fresh copied
details bypass saved device access, including credentials revoked by Host.
Expired or malformed details show an error without replacing existing fields.

### Scan to pair a phone

Open **Add a Device** on Host, then **Scan QR Code** in the mobile app's Host
connection form. The QR includes the numeric IP address, port and current pairing
code. Scanning starts the normal authenticated pairing flow and then offers the
Host panes. Choose the Wi-Fi or VPN address reachable from your phone in **Connection
address** when Host has multiple interfaces. Both devices still need network access
to that address; scanning does not create a tunnel.

The QR expires with the existing 60-second, single-use code. Refresh Code on Host
and scan again if it expires. Camera permission is requested only when scanning;
manual entry remains available if permission is denied or scanning is unsupported.
On Android, the scanner opens in portrait without a red scanning line. The Live
reader floats **Scroll Up** and **Scroll Down** in the lower right, with loading
or error feedback beside them and **Latest** below when paused. Each completed
scroll moves the reader to the top once. Switching panes or recreating the Android reader preserves subsequent local
reading positions instead of repeating that move.

On Android, Chat opens when the Host can provide a conversation. A new Codex or
Claude session with an opening message shows Chat while it waits for the Host's
transcript, with Terminal available from the pane toolbar. A session started without
an opening message opens Chat when the Host detects the agent, and says where to start. Chat exposes earlier
rows in pages. The independent Terminal History reader shows the captured time
and loaded line range and retains the reading position when loading earlier lines.
Pull down on the Agents list to refresh it. You can switch between saved
Hosts, and a rejected or cancelled pairing keeps the current Host selected.

From the Android welcome screen, **Try the Demo** opens a sample Mac, without
pairing or sending any traffic to a Host. Messages sent to a working demo agent
queue until its turn finishes. **Stop** interrupts that turn and starts the
next queued message. Demo Terminal paging moves through the sample pane’s actual
text, and a new demo session opens in the selected worktree. Use **Settings → Exit Demo**
to discard the sample sessions.
Android Settings includes paired Hosts, **Agent Profiles**, **Projects** and About.

Android offers the same setup from the phone as iOS (see "Create and send from iOS"): **Add
Project…**, **Add Profile…** and **Edit “<name>”…** in New Session, the Settings pages for each
Host, and the first steps on an empty Agents screen. The sheets are full-screen dialogs. The
rules are the same: nothing is stored before **Save** or **Add**, an unrestricted Profile asks
first, a save that the Mac did not confirm is repeated only on the same run of Prowl, and
otherwise the app reads the Mac before it reports the save. The demo Mac answers these
commands in memory.

### Native history appearance on Mac

When both Macs support styled scrollback, **Scroll Up/Down** keeps the same
terminal renderer, font, font size and colors used by the live Mirror display.
This is separate from **History**, which remains a retained-text snapshot.
Older Hosts, histories exceeding the replay limit, or a viewport that cannot be
reconstructed safely use the existing **Host scrollback · Plain text** fallback.
Mobile clients continue using text-v1 and require no update for this feature.
Mac frame updates also work with a fixed Ghostty `title`, including after a config
reload. If the local replica cannot confirm frame parsing within 30 seconds,
Mirror disconnects with an error rather than silently stopping updates. Reconnect
to try again.
