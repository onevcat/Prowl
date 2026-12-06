#!/usr/bin/env bash
# Show, for each platform, what changed since its last release.
#
# Usage: ./scripts/release-changes.sh [--json] [PLATFORM...]
#
# PLATFORM is macos, ios or android; none means every platform. For each platform the script
# finds its last release tag (see release-platforms.sh) and counts the commits since that tag
# that change the platform's sources. Merge commits are not counted.
#
# Output: one line per platform, or a JSON array with --json:
#   platform, previous_tag, commits (count), pipeline (true when a release pipeline exists)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR/.."
# shellcheck source=release-platforms.sh
source "$SCRIPT_DIR/release-platforms.sh"

JSON=0
PLATFORMS=()
for arg in "$@"; do
  case "$arg" in
    --json) JSON=1 ;;
    -h | --help)
      sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      release_platform_tag_glob "$arg" >/dev/null || {
        echo "error: unknown platform: $arg (expected: ${RELEASE_PLATFORMS[*]})" >&2
        exit 2
      }
      PLATFORMS+=("$arg")
      ;;
  esac
done
[[ ${#PLATFORMS[@]} -gt 0 ]] || PLATFORMS=("${RELEASE_PLATFORMS[@]}")

rows=()
for platform in "${PLATFORMS[@]}"; do
  previous="$(release_platform_previous_tag "$platform" || true)"
  paths=()
  while IFS= read -r path; do paths+=("$path"); done < <(release_platform_paths "$platform")
  if [[ -n "$previous" ]]; then
    count="$(git rev-list --count --no-merges "$previous..HEAD" -- "${paths[@]}")"
  else
    count="$(git rev-list --count --no-merges HEAD -- "${paths[@]}")"
  fi
  pipeline=false
  release_platform_has_pipeline "$platform" && pipeline=true
  rows+=("$platform|$previous|$count|$pipeline")
done

if [[ "$JSON" -eq 1 ]]; then
  printf '%s\n' "${rows[@]}" | jq -R -s -c '
    split("\n") | map(select(length > 0) | split("|")
      | {platform: .[0], previous_tag: (if .[1] == "" then null else .[1] end),
         commits: (.[2] | tonumber), pipeline: (.[3] == "true")})'
else
  printf '%-8s  %-24s  %7s  %s\n' PLATFORM PREVIOUS_TAG COMMITS PIPELINE
  for row in "${rows[@]}"; do
    IFS='|' read -r platform previous count pipeline <<<"$row"
    printf '%-8s  %-24s  %7s  %s\n' "$platform" "${previous:-<none>}" "$count" "$pipeline"
  done
fi
