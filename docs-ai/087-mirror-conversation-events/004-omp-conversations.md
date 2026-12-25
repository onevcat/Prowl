# Oh My Pi conversations (#1320)

The Mac already knows which session an Oh My Pi pane drives and receives its status
through OSC 7501. Use those sources, as for Claude Code and Codex. Do not search for a
recent transcript, follow child sessions, or infer idle from the last tool result. Pi is a
different agent.

A new OMP pane can wait at setup without a transcript. In that state the resolver
can return another pane's session as the only recent file, even from a different
directory. Treat `.recentFile` as pending for OMP in both the roster and the feed.
Wait for process evidence or a transcript match. Do not change agent detection or
opt OMP into push previews.

Keep the OMP format on the Mac. Send public text and tool events over `conversation-v1`.
An edit can include the reported diff within the existing 8 KiB limit, not the original
and replacement files. Do not forward raw arguments, provider history or thinking blocks.

On iOS, open a new OMP session in Chat. Reuse the same wait for the first message and
Terminal fallback as for Claude Code and Codex. The Host still decides whether an
existing pane can serve Chat. Answer OMP menus in Terminal.
