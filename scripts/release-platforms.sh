#!/usr/bin/env bash
# The platforms that Prowl releases, and what each one is made of.
#
# Source this file from a release script. A platform has:
#   - a tag pattern: the tag that marks each of its releases;
#   - source paths: a commit that changes one of them changes what the platform ships;
#   - a release pipeline, or none yet.
#
# Each platform has its own tags, so a platform can be released alone, and each one finds its
# previous release by its own tags.

# shellcheck disable=SC2034 # The scripts that source this file read it.
RELEASE_PLATFORMS=(macos ios android)

# The tag that marks a release of the platform: `<prefix><VERSION>`.
release_platform_tag_prefix() {
  case "$1" in
    macos) echo "v" ;;
    ios) echo "mirror-ios/v" ;;
    android) echo "mirror-android/v" ;;
    *) return 1 ;;
  esac
}

# The `git describe --match` pattern of the platform's release tags. The macOS pattern starts
# with a digit, so it does not match the `mirror-*` tags.
release_platform_tag_glob() {
  case "$1" in
    macos) echo "v[0-9]*" ;;
    ios) echo "mirror-ios/v[0-9]*" ;;
    android) echo "mirror-android/v[0-9]*" ;;
    *) return 1 ;;
  esac
}

# Pathspecs of the sources that go into the platform's product, one per line.
release_platform_paths() {
  case "$1" in
    macos)
      # The app compiles Mirror/Shared and the relay protocol, and bundles docs/, skills/,
      # the CLI and the relay process.
      printf '%s\n' App CLI Shared Mirror/Shared Mirror/Relay ThirdParty docs skills \
        Workspace.swift Tuist.swift .package.resolved
      ;;
    ios)
      # The App Store listing changes with each release; it is not a reason to release.
      printf '%s\n' Mirror/iOS Mirror/Shared ':(exclude)Mirror/iOS/AppStore'
      ;;
    android)
      printf '%s\n' Mirror/Android
      ;;
    *) return 1 ;;
  esac
}

# Whether a release pipeline exists for the platform.
release_platform_has_pipeline() {
  case "$1" in
    macos | ios) return 0 ;;
    *) return 1 ;;
  esac
}

# The last release tag of the platform that is an ancestor of the ref (default: HEAD).
release_platform_previous_tag() {
  local platform="$1" ref="${2:-HEAD}"
  git describe --tags --abbrev=0 --match "$(release_platform_tag_glob "$platform")" "$ref" 2>/dev/null
}
