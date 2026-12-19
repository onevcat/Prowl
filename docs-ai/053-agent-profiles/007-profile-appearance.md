# 053.007 — Profile color and icon image

## Context

[003](003-profile-icons.md) gave a profile an optional SF Symbol and excluded colors and images,
because a global profile had no folder that owned an image. Since
[101](../101-portable-config-directory/000-plan.md) each profile has a portable folder, so that reason
is gone. onevcat asked for the color and image choices of a repository, and for sync of both.

## Decisions

- **Same model as a repository.** `AgentProfile.icon` is a `RepositoryIconSource` with the same stored
  string (a symbol name, or `@file:<name>`), and `AgentProfile.color` is a `RepositoryColorChoice`. A
  symbol name from an earlier version decodes unchanged.
- **The color also tints the brand icon.** The brand icons are template images. Thus two profiles of one
  runtime can differ by color only. Symbols and SVG images take the color; other images keep their own.
- **The image is next to `profile.json`**: `config/profiles/<UUID>/icon-<uuid>.<ext>`. Sync needs no new
  code: the config folder is what each transport copies.
- **Each import has a new file name.** When two Macs change one icon, Git reports a conflict in the text
  of `profile.json`, not in a binary file.
- **An import is small.** A bitmap becomes a PNG of at most 256 px without metadata. An SVG stays as it
  is, up to 512 KB. Git keeps each old image in its history.
- **A file name in `profile.json` is not trusted**, because it can come from another Mac. Prowl reads,
  copies and removes only a name that it makes itself, `icon-<UUID>.png` or `.svg`. Other files in the
  folder belong to the user and stay, also one named `icon-source.svg`.
- **The icon and color stay the launcher identity.** As in 003, live panes and Active Agents show the icon of the
  detected process.

## Change

- `App/Sources/Clients/AgentProfile/AgentProfileIconStore.swift` imports, copies and removes the images.
- `AgentProfileEditorFeature`: `setIcon`, `setColor`, `importIconImage`. A change removes the images that
  the profile no longer uses, but only after the settings are saved. A later choice cancels an import.
- `AgentProfilesFeature` removes the images with the profile. `ProfilesCommandHandler` copies the image
  for `profiles add --duplicate-of`.
- `ColorChoiceSwatches` is the color row of the repository settings, now shared with the profile editor.
- `profiles list` gives `icon` only for a symbol, as its contract says. Colors and images are not in the
  CLI or in Prowl Mirror.

## Limits

An earlier Prowl on another Mac shows no icon for an image, and removes the color when it edits that
profile.
