#!/usr/bin/env bash
# Generate release notes for the next release of one Prowl platform.
#
# Usage: ./scripts/release-notes.sh [--platform macos|ios] [VERSION]
#
# Compares HEAD against the platform's previous release tag (see release-platforms.sh),
# gathers the commits and pull requests that changed the platform's sources, and uses an LLM
# (Codex CLI) to produce user-facing notes. Each platform has its own notes: the macOS notes
# leave out changes of the Prowl Mirror apps, and the other way round.
#
# Output:
#   macos  build/release-notes.md      Markdown for CHANGELOG.md and the GitHub Release
#                                      (falls back to GitHub auto-notes without the LLM)
#   ios    build/release-notes-ios.txt Plain text for "What's New" on the App Store
# Review and edit the file before the release.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_DIR"
# shellcheck source=release-platforms.sh
source "$SCRIPT_DIR/release-platforms.sh"

log() { echo "[release-notes] $*"; }
die() { echo "error: $*" >&2; exit 1; }

# ── Arguments ────────────────────────────────────────────────────────────────

PLATFORM="macos"
VERSION=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --platform)
      [[ $# -ge 2 ]] || die "--platform needs a value"
      PLATFORM="$2"
      shift 2
      ;;
    --platform=*)
      PLATFORM="${1#--platform=}"
      shift
      ;;
    -*) die "unknown option: $1" ;;
    *)
      [[ -z "$VERSION" ]] || die "unexpected argument: $1"
      VERSION="$1"
      shift
      ;;
  esac
done

case "$PLATFORM" in
  macos) NOTES_FILE="build/release-notes.md" ;;
  ios) NOTES_FILE="build/release-notes-ios.txt" ;;
  *) die "no release notes for platform '$PLATFORM' (expected: macos, ios)" ;;
esac

PATHS=()
while IFS= read -r path; do PATHS+=("$path"); done < <(release_platform_paths "$PLATFORM")

# ── Repository ───────────────────────────────────────────────────────────────

origin_repo_from_remote() {
  local remote_url
  remote_url="$(git remote get-url origin 2>/dev/null || true)"
  [[ -z "$remote_url" ]] && return 1
  local repo
  repo="$(echo "$remote_url" | sed -E 's#^(git@github.com:|ssh://git@github.com/|https://github.com/)##; s#\.git$##')"
  [[ "$repo" == */* ]] && echo "$repo" && return 0
  return 1
}

REPO="${GH_REPO:-$(origin_repo_from_remote || true)}"
[[ -z "$REPO" ]] && REPO="$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null || true)"
[[ -z "$REPO" ]] && die "cannot determine GitHub repository"

# ── Version ──────────────────────────────────────────────────────────────────

TAG_PREFIX="$(release_platform_tag_prefix "$PLATFORM")"
if [[ -z "$VERSION" ]]; then
  VERSION="$(date +%Y.%-m.%-d)"
  # Only the macOS version takes a same-day suffix; iOS allows three components.
  if [[ "$PLATFORM" == "macos" ]]; then
    suffix=1
    while git rev-parse "$TAG_PREFIX$VERSION" >/dev/null 2>&1; do
      suffix=$((suffix + 1))
      VERSION="$(date +%Y.%-m.%-d).$suffix"
    done
  fi
fi

TAG="$TAG_PREFIX$VERSION"

# ── Determine range ──────────────────────────────────────────────────────────

# If tag already exists, use it as the end point; otherwise use HEAD.
if git rev-parse "$TAG" >/dev/null 2>&1; then
  END_REF="$TAG"
else
  END_REF="HEAD"
fi

PREV_TAG="$(release_platform_previous_tag "$PLATFORM" "$END_REF^" || true)"
if [[ -n "$PREV_TAG" ]]; then
  RANGE="$PREV_TAG..$END_REF"
else
  RANGE=""
fi

log "platform: $PLATFORM"
log "version: $VERSION"
log "range: ${RANGE:-<all commits>}"

# ── Context ──────────────────────────────────────────────────────────────────

# The pull requests whose merge changed the platform's sources. A merge commit is not listed
# by `git log -- <paths>` (it matches its second parent), so compare each first-parent merge
# with its first parent.
platform_pull_requests() {
  local range="$1" sha subject
  while IFS=' ' read -r sha subject; do
    git diff --quiet "$sha^1" "$sha" -- "${PATHS[@]}" && continue
    grep -oE '#[0-9]+' <<<"$subject" | tr -d '#' || true
  done < <(git log --first-parent --merges --format='%H %s' "$range") | sort -un
}

gather_context() {
  local range="$1"
  echo "=== Commits ($range) ==="
  git log --no-merges --pretty=format:'%s' "$range" -- "${PATHS[@]}"
  echo ""
  echo ""
  echo "=== Merged Pull Requests ==="
  local pr pr_json
  for pr in $(platform_pull_requests "$range"); do
    pr_json="$(gh pr view "$pr" --repo "$REPO" --json title,body 2>/dev/null || true)"
    if [[ -n "$pr_json" ]]; then
      echo "--- PR #$pr ---"
      echo "$pr_json" | jq -r '"Title: \(.title)\nBody:\n\(.body)"'
      echo ""
    fi
  done
  echo ""
  echo "=== Diff Stats ==="
  git diff --stat "$range" -- "${PATHS[@]}"
}

# ── Prompts ──────────────────────────────────────────────────────────────────

MACOS_PROMPT="$(cat <<'PROMPT'
You are writing release notes for **Prowl**, a macOS app that runs multiple
coding agents in parallel, each in its own terminal tab.

Given the raw context below (commits, PR descriptions, diff stats), produce a
concise, user-facing changelog in Markdown.

## Rules

1. **Audience**: Prowl end-users (developers). They care about what changed in
   their day-to-day experience, not internal code structure.
2. **Include only user-visible changes**: new features, behavior changes, UX
   improvements, notable bug fixes. Skip pure refactors, test-only changes,
   CI tweaks, dependency bumps, and code-style changes unless they affect
   the user.
3. **Teach naturally**: when a change introduces a new shortcut, workflow, or
   setting, briefly explain how to use it (e.g. "Press ⌥⌘↩ to toggle
   Canvas view").
4. **Tone**: clear, professional, friendly. No marketing fluff, no emoji, no
   exclamation marks, no "we're excited".
5. **Format**:
   - Start with a one-line summary sentence of the release theme if there is a
     clear one; otherwise jump straight to the section.
   - Group items into sections using literal Markdown level-3 headings:
     `### New` for features/enhancements, `### Fixed` for bug fixes, and
     optionally `### Improved` for non-feature, non-bug enhancements. Omit a
     section if it has no items. Always use the `### ` heading syntax — never
     bold-paragraph forms like `**New**` or `**Fixed**`, and never `## `
     (which is reserved for the version header).
   - Use a flat bullet list (`-`) within each section.
   - Each bullet should be one or two sentences maximum.
   - End with nothing — no sign-off, no footer.
6. **Length**: aim for 3-8 bullets total. Merge trivial items. Omit if truly
   nothing is user-facing (output a single bullet: "- Internal improvements
   and stability fixes.").
7. **Language**: English only.
8. Output **only** the Markdown content. No preamble, no code fences.
9. Respect the release scope in the supplied context. Do not advertise hidden
   or deferred UI as available features. Keep maintainer diagnostics out of
   public notes. Use only the supplied context; do not run tools or edit files.
10. **Prowl Mirror is out of scope**: the iOS app has its own release notes,
   and the Android app is distributed as source only. Leave out what a person
   does or sees in those apps, also when the Mac side of the feature changed
   with it (for example a paired device that adds a project). Describe a Mac-side change of Remote
   Mirror only when it changes what a person does on the Mac itself.
PROMPT
)"

IOS_PROMPT="$(cat <<'PROMPT'
You are writing the "What's New" text of the App Store listing for **Prowl
Mirror**, the iPhone and iPad companion app of Prowl. Prowl is a macOS app
that runs coding agents in terminal panes; Prowl Mirror pairs with it, shows
the agents and their conversations, answers their prompts, and starts new
sessions.

Given the raw context below (commits, PR descriptions, diff stats), write the
text for this release.

## Rules

1. **Audience**: people who use the app on an iPhone or iPad. Describe what
   they can do or see now; never describe internal code, tests, or tooling.
2. **Include only user-visible changes of the iOS app**: features, behavior
   changes, and notable fixes. Leave out changes that only affect the Mac app,
   the CLI, or the Android app.
3. **Tone**: clear and friendly. No marketing fluff, no emoji, no exclamation
   marks.
4. **Format**: plain text, because the App Store shows no Markdown. One line
   per change, each starting with "• ". No headings, no bold, no links, no
   code formatting. Each line is one sentence, two at most.
5. **Length**: 2-6 lines, under 600 characters in total. Merge small items.
   When nothing is user-facing, write a single line: "• Fixes and
   improvements."
6. **Mac requirement**: when a change needs features that this release adds
   to Prowl on the Mac, end with one separate line after an empty line:
   "<Feature> needs Prowl <VERSION> or later on your Mac." Leave
   "<VERSION>" in place; the maintainer fills it in.
7. **Language**: English only. Do not name specific third-party agents (such
   as Claude Code or Codex); say "agent".
8. Output **only** the text. No preamble, no code fences. Use only the
   supplied context; do not run tools or edit files.
PROMPT
)"

# ── LLM generation ───────────────────────────────────────────────────────────

generate_llm_notes() {
  local range="$1"
  local prompt
  case "$PLATFORM" in
    macos) prompt="$MACOS_PROMPT" ;;
    ios) prompt="$IOS_PROMPT" ;;
  esac

  local notes_file
  notes_file="$(mktemp)"
  local generation_status=0
  {
    printf '%s\n\n%s\n' "$prompt" '--- RAW CONTEXT ---'
    gather_context "$range"
    printf '\n%s\n' '--- END ---'
  } | codex exec --sandbox read-only --ephemeral --color never \
    --output-last-message "$notes_file" - \
    > "build/release-notes-generation-$PLATFORM.log" 2>&1 || generation_status=$?

  if [[ "$generation_status" -eq 0 ]] && [[ -s "$notes_file" ]] \
    && [[ "$(wc -l < "$notes_file")" -ge 1 ]]; then
    cat "$notes_file"
    printf '\n'
    rm -f "$notes_file"
    return 0
  fi
  rm -f "$notes_file"
  echo "[release-notes] Codex generation failed (exit $generation_status); see build/release-notes-generation-$PLATFORM.log" >&2
  return 1
}

# The fallback lists the platform's commits. GitHub auto-notes know nothing about platforms,
# so only macOS (whose tags are the GitHub Releases) uses them, and only for a full range.
generate_fallback_notes() {
  local range="$1"
  if [[ "$PLATFORM" == "macos" && -n "$range" ]]; then
    gh api "repos/$REPO/releases/generate-notes" \
      -f tag_name="$TAG" -f previous_tag_name="$PREV_TAG" \
      --jq '.body' 2>/dev/null && return 0
  fi
  local bullet='- '
  [[ "$PLATFORM" == "ios" ]] && bullet='• '
  if [[ -n "$range" ]]; then
    git log --no-merges --pretty=format:"$bullet%s" "$range" -- "${PATHS[@]}"
  else
    git log --no-merges --pretty=format:"$bullet%s" -20 -- "${PATHS[@]}"
  fi
}

# ── Validation ───────────────────────────────────────────────────────────────

# Lint a release-notes file against the CHANGELOG format used by Prowl-Site.
# Returns 0 on clean, 1 if violations were found (also prints them).
# Section headings must be `### New` / `### Fixed` / `### Improved` (level 3)
# so they sit one level below the `## [VERSION]` header that release.sh
# prepends. Bold paragraphs (`**Fixed**`) and `## Fixed` are both rejected:
# the site CSS targets `:global(h3)`, so anything else renders unstyled.
lint_macos_notes() {
  local file="$1"
  local violations=()

  # Bold-paragraph section headers (whole-line)
  if grep -nE '^\*\*(New|Fixed|Improved)\*\*[[:space:]]*$' "$file" >/dev/null; then
    while IFS= read -r line; do
      violations+=("$line  (use '### …' instead of bold paragraph)")
    done < <(grep -nE '^\*\*(New|Fixed|Improved)\*\*[[:space:]]*$' "$file")
  fi

  # Level-2 section headers (collide with the version header)
  if grep -nE '^## (New|Fixed|Improved)[[:space:]]*$' "$file" >/dev/null; then
    while IFS= read -r line; do
      violations+=("$line  (use '### …' instead of '## …')")
    done < <(grep -nE '^## (New|Fixed|Improved)[[:space:]]*$' "$file")
  fi

  if [[ ${#violations[@]} -gt 0 ]]; then
    echo "release-notes format violations in $file:" >&2
    printf '  %s\n' "${violations[@]}" >&2
    return 1
  fi
  return 0
}

# App Store "What's New": plain text, at most 4000 characters.
lint_ios_notes() {
  local file="$1"
  local violations=()
  local length
  length="$(python3 -c 'import sys; print(len(open(sys.argv[1], encoding="utf-8").read().strip()))' "$file")"
  [[ "$length" -le 4000 ]] || violations+=("$length characters; the App Store allows 4000")
  while IFS= read -r line; do
    violations+=("$line  (plain text only: no Markdown headings, bold, or code)")
  done < <(grep -nE '^#|\*\*|`' "$file" || true)
  if [[ ${#violations[@]} -gt 0 ]]; then
    echo "What's New violations in $file:" >&2
    printf '  %s\n' "${violations[@]}" >&2
    return 1
  fi
  return 0
}

# ── Generate ─────────────────────────────────────────────────────────────────

mkdir -p build

if [[ -n "$RANGE" ]] && command -v codex >/dev/null 2>&1; then
  log "generating release notes with LLM..."
  if generate_llm_notes "$RANGE" > "$NOTES_FILE"; then
    log "release notes generated by LLM"
  else
    log "LLM generation failed, falling back to the commit list..."
    generate_fallback_notes "$RANGE" > "$NOTES_FILE"
  fi
else
  generate_fallback_notes "$RANGE" > "$NOTES_FILE"
fi

echo
echo "──── Release Notes: $PLATFORM $VERSION ────"
cat "$NOTES_FILE"
echo "──────────────────────────────────"
echo
log "saved to $NOTES_FILE"

case "$PLATFORM" in
  macos)
    if ! lint_macos_notes "$NOTES_FILE"; then
      log "fix the headings above (use '### New' / '### Fixed' / '### Improved'),"
      log "then re-run this script or edit $NOTES_FILE before invoking release.sh."
      exit 1
    fi
    log "review and edit the file if needed, then run:"
    log "  ./scripts/release.sh $VERSION"
    ;;
  ios)
    if ! lint_ios_notes "$NOTES_FILE"; then
      log "edit $NOTES_FILE before you write it into the App Store listing."
      exit 1
    fi
    log "review and edit the file if needed; the release-mirror-ios skill writes it into"
    log "  Mirror/iOS/AppStore/metadata/version/$VERSION/en-US.json (whatsNew)"
    ;;
esac
